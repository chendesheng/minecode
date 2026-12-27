//! Assertions and pointer locations share the same visible VT cells. The app
//! supplies only test-id cell rectangles through the test-only OSC metadata
//! record; no application model, view tree or internal editor state is read.
const std = @import("std");
const support = @import("support");
const vt = support.vt;
const dsl = @import("dsl.zig");
const Str = dsl.Str;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Cell = vt.Cell;
pub const Hit = struct { x: usize, y: usize, width: usize };
pub const LocatorRect = struct { x: usize, y: usize, right: usize, bottom: usize };
const Rect = LocatorRect;
const Span = struct { start: usize, end: usize };
const styles = [_]Str{ "default", "blinking-block", "steady-block", "blinking-underline", "steady-underline", "blinking-bar", "steady-bar" };
const metadata_prefix = "\x1b]777;minecode-testids;";

const LocatorEntry = struct {
    id: []u8,
    rects: []LocatorRect,
};

pub const LocatorTable = struct {
    allocator: Allocator,
    entries: []LocatorEntry = &.{},

    pub fn deinit(self: *LocatorTable) void {
        for (self.entries) |entry| {
            self.allocator.free(entry.id);
            self.allocator.free(entry.rects);
        }
        self.allocator.free(self.entries);
        self.entries = &.{};
    }

    pub fn lookup(self: *const LocatorTable, id: Str) ?[]const LocatorRect {
        for (self.entries) |entry| {
            if (mem.eql(u8, entry.id, id)) return entry.rects;
        }
        return null;
    }

    fn clear(self: *LocatorTable) void {
        for (self.entries) |entry| {
            self.allocator.free(entry.id);
            self.allocator.free(entry.rects);
        }
        self.allocator.free(self.entries);
        self.entries = &.{};
    }
};

fn rectsTouch(a: LocatorRect, b: LocatorRect) bool {
    const x_overlap = a.x < b.right and b.x < a.right;
    const y_overlap = a.y < b.bottom and b.y < a.bottom;
    const x_touch = a.x <= b.right and b.x <= a.right;
    const y_touch = a.y <= b.bottom and b.y <= a.bottom;
    return (x_overlap and y_touch) or (y_overlap and x_touch);
}

fn mergeLocatorRects(arena: Allocator, raw: []const LocatorRect) ![]LocatorRect {
    var work: std.ArrayList(LocatorRect) = .empty;
    for (raw) |rect| {
        var duplicate = false;
        for (work.items) |existing| {
            if (std.meta.eql(existing, rect)) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) try work.append(arena, rect);
    }
    var merged = true;
    while (merged) {
        merged = false;
        outer: for (0..work.items.len) |i| {
            for (i + 1..work.items.len) |j| {
                if (!rectsTouch(work.items[i], work.items[j])) continue;
                const a = work.items[i];
                const b = work.items[j];
                work.items[i] = .{
                    .x = @min(a.x, b.x),
                    .y = @min(a.y, b.y),
                    .right = @max(a.right, b.right),
                    .bottom = @max(a.bottom, b.bottom),
                };
                _ = work.orderedRemove(j);
                merged = true;
                break :outer;
            }
        }
    }
    std.mem.sort(LocatorRect, work.items, {}, struct {
        fn less(_: void, a: LocatorRect, b: LocatorRect) bool {
            if (a.y != b.y) return a.y < b.y;
            if (a.x != b.x) return a.x < b.x;
            if (a.bottom != b.bottom) return a.bottom < b.bottom;
            return a.right < b.right;
        }
    }.less);
    return work.toOwnedSlice(arena);
}

fn metadataCoord(value: std.json.Value) !usize {
    return switch (value) {
        .integer => |n| if (n < 0) error.InvalidLocatorMetadata else std.math.cast(usize, n) orelse error.InvalidLocatorMetadata,
        else => error.InvalidLocatorMetadata,
    };
}

fn parseLocatorMetadata(allocator: Allocator, payload: Str) !LocatorTable {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, payload, .{}) catch return error.InvalidLocatorMetadata;
    if (root != .array) return error.InvalidLocatorMetadata;
    var grouped: std.StringHashMapUnmanaged(std.ArrayList(LocatorRect)) = .empty;
    for (root.array.items) |item| {
        if (item != .array or item.array.items.len != 5) return error.InvalidLocatorMetadata;
        const id_value = item.array.items[0];
        if (id_value != .string) return error.InvalidLocatorMetadata;
        const x = try metadataCoord(item.array.items[1]);
        const y = try metadataCoord(item.array.items[2]);
        const right = try metadataCoord(item.array.items[3]);
        const bottom = try metadataCoord(item.array.items[4]);
        if (x >= right or y >= bottom) return error.InvalidLocatorMetadata;
        const gop = try grouped.getOrPut(a, id_value.string);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, .{ .x = x, .y = y, .right = right, .bottom = bottom });
    }
    var entries: std.ArrayList(LocatorEntry) = .empty;
    errdefer {
        for (entries.items) |entry| {
            allocator.free(entry.id);
            allocator.free(entry.rects);
        }
        entries.deinit(allocator);
    }
    var iter = grouped.iterator();
    while (iter.next()) |kv| {
        const merged = try mergeLocatorRects(a, kv.value_ptr.items);
        const id = try allocator.dupe(u8, kv.key_ptr.*);
        errdefer allocator.free(id);
        const rects = try allocator.dupe(LocatorRect, merged);
        errdefer allocator.free(rects);
        try entries.append(allocator, .{ .id = id, .rects = rects });
    }
    const owned = try entries.toOwnedSlice(allocator);
    return .{ .allocator = allocator, .entries = owned };
}

pub const Terminal = struct {
    emulator: vt.TerminalEmulator = undefined,
    allocator: Allocator = undefined,
    locators: LocatorTable = .{ .allocator = undefined },
    payload: std.ArrayList(u8) = .empty,
    filtered: std.ArrayList(u8) = .empty,
    meta_state: enum { normal, prefix, payload } = .normal,
    meta_prefix: usize = 0,
    parse_error: ?anyerror = null,
    cursor_style: Str = "default",
    partial: usize = 0,
    digit: usize = 0,
    pub fn init(t: *Terminal, a: Allocator, io: std.Io, cols: u16, rows: u16) !void {
        t.allocator = a;
        t.locators = .{ .allocator = a };
        try t.emulator.init(a, io, .{ .cols = cols, .rows = rows, .scrollback_lines = 0, .host = .{ .context = t } });
    }
    pub fn deinit(t: *Terminal) void {
        t.locators.deinit();
        t.payload.deinit(t.allocator);
        t.filtered.deinit(t.allocator);
        t.emulator.deinit();
    }
    /// A single read can contain several synchronized updates. Expose each
    /// completed frame to assertions, even if its terminator spans two reads.
    pub fn feedFrame(t: *Terminal, transcript: Str, start: usize) usize {
        const marker = "\x1b[?2026l";
        const completed = if (mem.findPos(u8, transcript, start -| (marker.len - 1), marker)) |pos|
            pos + marker.len
        else
            transcript.len;
        // The TUI restores the cursor after the synchronized cell update.
        // Include those bytes unless another repaint would replace this one.
        const end = if (mem.findPos(u8, transcript, completed, "\x1b[?2026h") != null)
            completed
        else
            transcript.len;
        t.feed(transcript[start..end]);
        return end;
    }
    pub fn feed(t: *Terminal, data: Str) void {
        if (t.parse_error != null) return;
        t.filtered.clearRetainingCapacity();
        for (data) |byte| {
            t.stripMetadataByte(byte) catch |err| {
                t.parse_error = err;
                return;
            };
        }
        const clean = t.filtered.items;
        if (clean.len == 0) return;
        // The VT frame exports visibility and position. Track DECSCUSR, which
        // is not exported, even when a sequence spans several PTY reads.
        for (clean) |c| {
            if (c == 27) {
                t.partial = 1;
                continue;
            }
            t.partial = switch (t.partial) {
                1 => if (c == '[') 2 else 0,
                2 => if (c >= '0' and c <= '6') blk: {
                    t.digit = c - '0';
                    break :blk 3;
                } else if (c == ' ') blk: {
                    t.digit = 0;
                    break :blk 4;
                } else 0,
                3 => if (c == ' ') 4 else 0,
                4 => blk: {
                    if (c == 'q') t.cursor_style = styles[t.digit];
                    break :blk 0;
                },
                else => 0,
            };
        }
        t.emulator.feed(clean);
    }
    fn stripMetadataByte(t: *Terminal, byte: u8) !void {
        while (true) {
            switch (t.meta_state) {
                .normal => {
                    if (byte == 27) {
                        t.meta_state = .prefix;
                        t.meta_prefix = 1;
                        return;
                    }
                    try t.filtered.append(t.allocator, byte);
                    return;
                },
                .prefix => {
                    if (byte == metadata_prefix[t.meta_prefix]) {
                        t.meta_prefix += 1;
                        if (t.meta_prefix == metadata_prefix.len) {
                            t.meta_state = .payload;
                            t.meta_prefix = 0;
                            t.payload.clearRetainingCapacity();
                        }
                        return;
                    }
                    try t.filtered.appendSlice(t.allocator, metadata_prefix[0..t.meta_prefix]);
                    t.meta_state = .normal;
                    t.meta_prefix = 0;
                },
                .payload => {
                    if (byte == 0x07) {
                        t.meta_state = .normal;
                        const next = parseLocatorMetadata(t.allocator, t.payload.items) catch |err| return err;
                        t.locators.deinit();
                        t.locators = next;
                        t.payload.clearRetainingCapacity();
                        return;
                    }
                    if (t.payload.items.len >= 4 * 1024 * 1024) return error.InvalidLocatorMetadata;
                    try t.payload.append(t.allocator, byte);
                    return;
                },
            }
        }
    }
    pub fn frame(t: *Terminal, a: Allocator) !Screen {
        if (t.parse_error) |err| return err;
        try t.emulator.update();
        const f = t.emulator.frame;
        const cells = try a.alloc(Cell, @as(usize, f.rows) * f.cols);
        const offsets = try a.alloc(usize, cells.len + 1);
        var text: std.ArrayList(u8) = .empty;
        for (0..f.rows) |y| {
            const base = y * f.cols;
            const row = cells[base..][0..f.cols];
            t.emulator.readRow(y, 0, row);
            for (row, 0..) |cell, x| {
                offsets[base + x] = text.items.len;
                if (cell.spacer) continue;
                if (cell.grapheme) |g| {
                    var buf: [256]u8 = undefined;
                    var out = support.abi.Output.init(&buf);
                    support.abi.minecode_vt_grapheme(cell.codepoint, g, cell.grapheme_len, &out);
                    try text.appendSlice(a, out.slice());
                } else {
                    var buf: [4]u8 = undefined;
                    const n = try std.unicode.utf8Encode(if (cell.codepoint == 0) ' ' else @intCast(cell.codepoint), &buf);
                    try text.appendSlice(a, buf[0..n]);
                }
            }
        }
        offsets[cells.len] = text.items.len;
        return .{ .cols = f.cols, .rows = f.rows, .cells = cells, .offsets = offsets, .text = text.items, .cx = f.cursor_x, .cy = f.cursor_y, .visible = f.cursor_visible, .style = t.cursor_style, .held = f.held, .locators = &t.locators };
    }
};
pub const HighlightRun = struct {
    text: []const u8,
    fg: u32,
    style: u16,
};

pub const HighlightLine = struct {
    runs: []const HighlightRun,
    text: []const u8,
};

pub const HighlightSnapshot = struct {
    lines: []const HighlightLine,
};

pub const HighlightTarget = struct {
    locator: dsl.Locator,
    snapshot: HighlightSnapshot,
};

fn parseHexColor(value: []const u8) !u32 {
    if (value.len != 7 or value[0] != '#') return error.InvalidSnapshot;
    return std.fmt.parseInt(u32, value[1..], 16) catch error.InvalidSnapshot;
}

fn parseSnapshotStyle(value: []const u8) !u16 {
    var style: u16 = 0;
    for (value) |ch| switch (ch) {
        'b' => style |= 1,
        'i' => style |= 2,
        'u' => style |= 4,
        's' => style |= 8,
        else => return error.InvalidSnapshot,
    };
    return style;
}

pub fn parseHighlightSnapshot(allocator: Allocator, bytes: []const u8) !HighlightSnapshot {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{});
    if (root != .object) return error.InvalidSnapshot;
    const lines_value = root.object.get("lines") orelse return error.InvalidSnapshot;
    if (lines_value != .array) return error.InvalidSnapshot;
    const lines = try allocator.alloc(HighlightLine, lines_value.array.items.len);
    for (lines_value.array.items, lines) |item, *line| {
        if (item != .object) return error.InvalidSnapshot;
        const runs_value = item.object.get("runs") orelse return error.InvalidSnapshot;
        if (runs_value != .array) return error.InvalidSnapshot;
        const runs = try allocator.alloc(HighlightRun, runs_value.array.items.len);
        var total_len: usize = 0;
        for (runs_value.array.items, runs) |run_item, *run| {
            if (run_item != .array or run_item.array.items.len != 3) return error.InvalidSnapshot;
            const text_value = run_item.array.items[0];
            const color_value = run_item.array.items[1];
            const style_value = run_item.array.items[2];
            if (text_value != .string or color_value != .string or style_value != .string) return error.InvalidSnapshot;
            for (text_value.string) |ch| if (ch >= 0x80) return error.InvalidSnapshot;
            run.* = .{
                .text = text_value.string,
                .fg = try parseHexColor(color_value.string),
                .style = try parseSnapshotStyle(style_value.string),
            };
            total_len += run.text.len;
        }
        const text = try allocator.alloc(u8, total_len);
        var offset: usize = 0;
        for (runs) |run| {
            @memcpy(text[offset..][0..run.text.len], run.text);
            offset += run.text.len;
        }
        line.* = .{ .runs = runs, .text = text };
    }
    return .{ .lines = lines };
}

pub const Screen = struct {
    cols: usize,
    rows: usize,
    cells: []Cell,
    offsets: []usize,
    text: Str,
    cx: usize,
    cy: usize,
    visible: bool,
    style: Str,
    held: bool,
    locators: ?*const LocatorTable = null,

    const Regions = struct {
        cols: usize,
        rows: usize,
        whole: bool,
        rects: []const LocatorRect = &.{},
        index: usize = 0,

        fn next(self: *Regions) ?Rect {
            while (true) {
                if (self.whole) {
                    if (self.index != 0) return null;
                    self.index = 1;
                    if (self.cols == 0 or self.rows == 0) return null;
                    return .{ .x = 0, .y = 0, .right = self.cols, .bottom = self.rows };
                }
                if (self.index >= self.rects.len) return null;
                const raw = self.rects[self.index];
                self.index += 1;
                const x = @min(raw.x, self.cols);
                const y = @min(raw.y, self.rows);
                const right = @min(raw.right, self.cols);
                const bottom = @min(raw.bottom, self.rows);
                if (right <= x or bottom <= y) continue;
                return .{ .x = x, .y = y, .right = right, .bottom = bottom };
            }
        }
    };

    fn regions(s: *const Screen, l: *const dsl.Locator) Regions {
        if (l.test_id) |id| {
            const table = s.locators orelse return .{ .cols = s.cols, .rows = s.rows, .whole = false };
            return .{ .cols = s.cols, .rows = s.rows, .whole = false, .rects = table.lookup(id) orelse &.{} };
        }
        return .{ .cols = s.cols, .rows = s.rows, .whole = true };
    }

    pub fn hasTestId(s: *const Screen, id: Str) bool {
        const table = s.locators orelse return false;
        const rects = table.lookup(id) orelse return false;
        return rects.len != 0;
    }

    fn bytes(s: Screen, start: usize, end: usize) Str {
        return s.text[s.offsets[start]..s.offsets[end]];
    }

    fn span(s: Screen, r: Rect, l: dsl.Locator, y: usize) ?Span {
        const index = y - r.y + 1;
        if (l.row_number) |n| if (index != if (n == dsl.last) r.bottom - r.y else n) return null;
        if (index < l.top or index > l.bottom) return null;
        const base = y * s.cols;
        const line = s.bytes(base + r.x, base + r.right);
        if (l.on_row) |needle| if (mem.find(u8, line, needle) == null) return null;
        if (l.exclude_row) |needle| if (mem.find(u8, line, needle) != null) return null;
        var start = base + @min(r.x +| (l.left - 1), r.right);
        var end = base + @min(r.x +| l.right, r.right);
        if (start < end and s.cells[start].spacer) start += 1;
        if (end > start and end < base + s.cols and s.cells[end].spacer) end -= 1;
        return .{ .start = start, .end = end };
    }
    pub fn selectedText(s: Screen, a: Allocator, l: *const dsl.Locator) !?Str {
        var out: std.ArrayList(u8) = .empty;
        var any = false;
        var parts = s.regions(l);
        while (parts.next()) |r| {
            for (r.y..r.bottom) |y| {
                const range = s.span(r, l.*, y) orelse continue;
                if (any) try out.append(a, '\n');
                any = true;
                try out.appendSlice(a, mem.trimEnd(u8, s.bytes(range.start, range.end), " "));
            }
        }
        return if (any) out.items else null;
    }
    pub fn styledText(s: Screen, a: Allocator, l: *const dsl.Locator) !?Str {
        if (l.fg == null and l.bg == null) return s.selectedText(a, l);
        var out: std.ArrayList(u8) = .empty;
        var any_row = false;
        var any_run = false;
        var parts = s.regions(l);
        while (parts.next()) |r| {
            for (r.y..r.bottom) |y| {
                const range = s.span(r, l.*, y) orelse continue;
                any_row = true;
                var in_run = false;
                var cell_i = range.start;
                while (cell_i < range.end) : (cell_i += 1) {
                    const cell = s.cells[cell_i];
                    if (cell.spacer) continue;
                    const fg_ok = if (l.fg) |c| (cell.fg & 0xffffff == c) else true;
                    const bg_ok = if (l.bg) |c| (cell.bg & 0xffffff == c) else true;
                    if (fg_ok and bg_ok) {
                        if (!in_run) {
                            if (any_run) try out.append(a, '\n');
                            any_run = true;
                            in_run = true;
                        }
                        try out.appendSlice(a, s.text[s.offsets[cell_i]..s.offsets[cell_i + 1]]);
                    } else {
                        in_run = false;
                    }
                }
            }
        }
        return if (any_row) out.items else null;
    }
    pub fn isVisible(s: Screen, l: *const dsl.Locator) bool {
        var parts = s.regions(l);
        while (parts.next()) |r| {
            for (r.y..r.bottom) |y| {
                if (s.span(r, l.*, y) != null) return true;
            }
        }
        return false;
    }
    pub fn snapshotAnsi(s: Screen, a: Allocator, l: *const dsl.Locator) !Str {
        var out: std.ArrayList(u8) = .empty;
        var parts = s.regions(l);
        while (parts.next()) |r| {
            for (r.y..r.bottom) |y| {
                const range = s.span(r, l.*, y) orelse continue;
                const row = s.bytes(range.start, range.end);
                const limit = mem.trimEnd(u8, row, " ").len;
                const line_start = s.offsets[range.start];
                var emitted = false;
                var prev_fg: ?u32 = null;
                var prev_bg: u32 = 0;
                var prev_attrs: u16 = 0;
                for (range.start..range.end) |cell_index| {
                    if (s.cells[cell_index].spacer) continue;
                    if (s.offsets[cell_index] - line_start >= limit) break;
                    const cell_end = @min(s.offsets[cell_index + 1], line_start + limit);
                    if (cell_end <= s.offsets[cell_index]) continue;
                    const glyph = s.text[s.offsets[cell_index]..cell_end];
                    const cell = s.cells[cell_index];
                    const bg = cell.bg & 0xffffff;
                    const raw_attrs = cell.attrs & 0x0f;
                    // Blank spaces without underline/strikethrough have no visible
                    // foreground glyph; Windows ConPTY normalizes their fg/bold/italic.
                    const blank = mem.eql(u8, glyph, " ") and (raw_attrs & 0x0c) == 0;
                    const fg: ?u32 = if (blank) null else (cell.fg & 0xffffff);
                    const attrs: u16 = if (blank) 0 else raw_attrs;
                    if (!emitted or fg != prev_fg or bg != prev_bg or attrs != prev_attrs) {
                        var buf: [96]u8 = undefined;
                        var end: usize = 0;
                        @memcpy(buf[0..3], "\x1b[0");
                        end = 3;
                        for ([_]struct { bit: u16, code: []const u8 }{
                            .{ .bit = 1, .code = ";1" },
                            .{ .bit = 2, .code = ";3" },
                            .{ .bit = 4, .code = ";4" },
                            .{ .bit = 8, .code = ";9" },
                        }) |attr| {
                            if (attrs & attr.bit != 0) {
                                @memcpy(buf[end..][0..attr.code.len], attr.code);
                                end += attr.code.len;
                            }
                        }
                        if (fg) |color| {
                            const fg_part = std.fmt.bufPrint(buf[end..], ";38;2;{d};{d};{d}", .{
                                (color >> 16) & 0xff, (color >> 8) & 0xff, color & 0xff,
                            }) catch unreachable;
                            end += fg_part.len;
                        }
                        const bg_part = std.fmt.bufPrint(buf[end..], ";48;2;{d};{d};{d}m", .{
                            (bg >> 16) & 0xff, (bg >> 8) & 0xff, bg & 0xff,
                        }) catch unreachable;
                        end += bg_part.len;
                        try out.appendSlice(a, buf[0..end]);
                        prev_fg = fg;
                        prev_bg = bg;
                        prev_attrs = attrs;
                        emitted = true;
                    }
                    try out.appendSlice(a, glyph);
                }
                if (emitted) try out.appendSlice(a, "\x1b[0m");
                try out.append(a, '\n');
            }
        }
        return out.items;
    }
    fn snapshotEq(expected: Str, actual: Str) bool {
        var i: usize = 0;
        var j: usize = 0;
        while (j < actual.len) {
            if (i < expected.len and expected[i] == '\r' and (i + 1 == expected.len or expected[i + 1] == '\n')) {
                i += 1;
                continue;
            }
            if (i >= expected.len or expected[i] != actual[j]) return false;
            i += 1;
            j += 1;
        }
        while (i < expected.len and expected[i] == '\r') i += 1;
        return i == expected.len;
    }
    pub fn matchesScreenSnapshot(s: Screen, a: Allocator, l: *const dsl.Locator, expected: Str) !bool {
        return snapshotEq(expected, try s.snapshotAnsi(a, l));
    }
    fn column(s: Screen, range: Span, offset: usize) usize {
        var x = range.start;
        while (x < range.end and (s.offsets[x] < offset or s.cells[x].spacer)) x += 1;
        return x;
    }
    fn styled(s: Screen, start: usize, end: usize, loc: dsl.Locator) bool {
        for (s.cells[start..end]) |c| {
            if (c.spacer) continue;
            if (loc.fg) |color| if (c.fg & 0xffffff != color) return false;
            if (loc.bg) |color| if (c.bg & 0xffffff != color) return false;
        }
        return true;
    }
    pub const Results = struct { first: ?Hit = null, count: usize = 0, rows: usize = 0, cursor: bool = false };
    pub fn search(s: Screen, loc: dsl.Locator, needle: Str) Results {
        var result: Results = .{};
        var parts = s.regions(&loc);
        while (parts.next()) |r| {
            for (r.y..r.bottom) |y| {
                const range = s.span(r, loc, y) orelse continue;
                result.rows += 1;
                if (needle.len == 0) {
                    const pos = y * s.cols + s.cx;
                    if (s.cy == y and pos >= range.start and pos < range.end) result.cursor = true;
                    continue;
                }
                var offset = s.offsets[range.start];
                while (mem.findPos(u8, s.text[0..s.offsets[range.end]], offset, needle)) |found| {
                    offset = found + needle.len;
                    const x = s.column(range, found);
                    const end = s.column(range, offset);
                    if (x >= end or !s.styled(x, end, loc)) continue;
                    const hit = Hit{ .x = x % s.cols, .y = y, .width = end - x };
                    if (result.first == null) result.first = hit;
                    if (s.cx == hit.x and s.cy == y) result.cursor = true;
                    result.count += 1;
                }
            }
        }
        return result;
    }
    pub fn matchesHighlightSnapshot(s: Screen, locator: *const dsl.Locator, snapshot: *const HighlightSnapshot) bool {
        var next_line: usize = 0;
        var rects = s.regions(locator);
        while (rects.next()) |r| {
            var y = r.y;
            while (y < r.bottom) : (y += 1) {
                if (next_line >= snapshot.lines.len) return true;
                const base = y * s.cols;
                const row_start = base + r.x;
                const row_end = base + r.right;
                if (row_end <= row_start) continue;
                const row_text = s.bytes(row_start, row_end);
                const line = snapshot.lines[next_line];
                if (line.text.len == 0 or line.text.len > row_text.len) continue;
                const found = mem.find(u8, row_text, line.text) orelse continue;
                // Code starts after the line-number gutter, and nothing but
                // padding may follow the expected line on this row.
                var gutter_ok = true;
                for (row_text[0..found]) |ch| {
                    if (!(std.ascii.isDigit(ch) or ch == ' ')) {
                        gutter_ok = false;
                        break;
                    }
                }
                if (!gutter_ok) continue;
                for (row_text[found + line.text.len ..]) |ch| {
                    // Allow spaces and the non-ASCII scrollbar glyphs painted
                    // at the right edge of the editor content.
                    if (ch != ' ' and ch < 0x80) {
                        gutter_ok = false;
                        break;
                    }
                }
                if (!gutter_ok) continue;
                const start_byte = s.offsets[row_start] + found;
                var first_cell: ?usize = null;
                var cell_index = row_start;
                while (cell_index < row_end) : (cell_index += 1) {
                    if (!s.cells[cell_index].spacer and s.offsets[cell_index] == start_byte) {
                        first_cell = cell_index;
                        break;
                    }
                }
                const start_cell = first_cell orelse continue;
                var offset: usize = 0;
                var colors_ok = true;
                for (line.runs) |run| {
                    for (run.text) |ch| {
                        const cell_at = start_cell + offset;
                        if (cell_at >= row_end or s.cells[cell_at].spacer) {
                            colors_ok = false;
                            break;
                        }
                        if (ch != ' ') {
                            const cell = s.cells[cell_at];
                            if (cell.fg & 0xffffff != run.fg or (cell.attrs & 0x0f) != run.style) {
                                colors_ok = false;
                                break;
                            }
                        }
                        offset += 1;
                    }
                    if (!colors_ok) break;
                }
                if (!colors_ok) continue;
                next_line += 1;
            }
        }
        return next_line == snapshot.lines.len;
    }

    pub const CursorInfo = struct {
        visible: bool = false,
        style: ?Str = null,
        shape: ?Str = null,
        blinking: ?bool = null,
        col: ?i64 = null,
        row: ?i64 = null,
    };

    pub fn cursorInfo(s: Screen, maybe_loc: ?dsl.Locator) CursorInfo {
        if (!s.visible) return .{};
        if (maybe_loc) |loc| {
            if (!s.search(loc, loc.text orelse "").cursor) return .{};
        }
        const shape: Str = if (mem.findScalar(u8, s.style, '-')) |dash| s.style[dash + 1 ..] else s.style;
        const blinking: ?bool = if (dsl.starts(s.style, "blinking-"))
            true
        else if (dsl.starts(s.style, "steady-"))
            false
        else
            null;
        return .{
            .visible = true,
            .style = s.style,
            .shape = shape,
            .blinking = blinking,
            .col = @intCast(s.cx + 1),
            .row = @intCast(s.cy + 1),
        };
    }

    pub fn dump(s: Screen, a: Allocator) !Str {
        var out: std.ArrayList(u8) = .empty;
        for (0..s.rows) |y| {
            try out.appendSlice(a, s.bytes(y * s.cols, (y + 1) * s.cols));
            try out.append(a, '\n');
        }
        return out.items;
    }
};

pub const MouseKind = enum { click, hover, drag, scroll };
pub const MouseAction = struct {
    kind: MouseKind,
    right_button: bool = false,
    count: usize = 1,
    direction: Str = "",
};

pub fn mouse(a: Allocator, action: MouseAction, hit: Hit) !Str {
    const x = hit.x + 1;
    const y = hit.y + 1;
    const fmt = std.fmt.allocPrint;
    const one = switch (action.kind) {
        .click => blk: {
            const code: u8 = if (action.right_button) 2 else 0;
            break :blk try fmt(a, "\x1b[<{d};{d};{d}M\x1b[<{d};{d};{d}m", .{ code, x, y, code, x, y });
        },
        .drag => try fmt(a, "\x1b[<0;{d};{d}M\x1b[<32;{d};{d}M\x1b[<0;{d};{d}m", .{ x, y, x + hit.width, y, x + hit.width, y }),
        .hover => try fmt(a, "\x1b[<35;{d};{d}M", .{ x, y }),
        .scroll => blk: {
            const dirs = std.StaticStringMap(u8).initComptime(.{ .{ "up", 64 }, .{ "down", 65 }, .{ "left", 66 }, .{ "right", 67 } });
            break :blk try fmt(a, "\x1b[<{d};{d};{d}M", .{ dirs.get(action.direction).?, x, y });
        },
    };
    var result: std.ArrayList(u8) = .empty;
    for (0..action.count) |_| try result.appendSlice(a, one);
    return result.items;
}

test "split frames, Unicode cells, colors and cursor state are terminal observations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Terminal = .{};
    try t.init(std.testing.allocator, std.testing.io, 24, 6);
    defer t.deinit();
    t.feed("\x1b[?20");
    t.feed("26h\x1b[4:3m\x1b[38;2;1;2;3m\xe4");
    try std.testing.expect((try t.frame(a)).held);
    t.feed("\xb8\xadHello\x1b[4 ");
    t.feed("q\x1b[?2026l");
    const s = try t.frame(a);
    try std.testing.expect(!s.held and s.visible and dsl.eq(s.style, "steady-underline"));
    const cinfo = s.cursorInfo(null);
    try std.testing.expect(cinfo.visible and dsl.eq(cinfo.style.?, "steady-underline") and dsl.eq(cinfo.shape.?, "underline") and cinfo.blinking.? == false);
    var loc = dsl.Locator{ .fg = 0x010203 };
    try std.testing.expectEqual(2, s.search(loc, "Hello").first.?.x);
    loc.left = 2;
    try std.testing.expect(s.search(loc, "中").first == null);
    t.feed("\x1b[?25l\x1b[2J");
    const cleared = try t.frame(a);
    try std.testing.expect(!cleared.visible and cleared.search(loc, "Hello").first == null);
}

test "one PTY read can finish the copy flash and restore the selection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Terminal = .{};
    try t.init(std.testing.allocator, std.testing.io, 24, 6);
    defer t.deinit();
    const flash = "\x1b[?2026h\x1b[48;2;235;188;98mbravo\x1b[?2026l";
    const output = flash ++ "\x1b[?25l\x1b[?2026h\r\x1b[48;2;52;86;120mbravo\x1b[?2026l\x1b[?25h";
    const split = flash.len - 2;
    const start = t.feedFrame(output[0..split], 0);
    try std.testing.expect((try t.frame(a)).held);
    const next = t.feedFrame(output, start);
    var loc = dsl.Locator{ .bg = 0xebbc62 };
    try std.testing.expect((try t.frame(a)).search(loc, "bravo").first != null);
    try std.testing.expectEqual(output.len, t.feedFrame(output, next));
    loc.bg = 0x345678;
    const restored = try t.frame(a);
    try std.testing.expect(restored.visible and restored.search(loc, "bravo").first != null);
}

test "mouse actions address terminal columns within the selected frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Terminal = .{};
    try t.init(std.testing.allocator, std.testing.io, 16, 5);
    defer t.deinit();
    t.feed("  ╭────╮╭──────╮\r\n  │中  ││a中 b │\r\n  ╰────╯╰──────╯");
    t.feed("\x1b]777;minecode-testids;[[\"editor\",9,1,15,2],[\"sidebar\",3,1,7,2]]\x07");
    const s = try t.frame(a);
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "sidebar", .exclude_row = "b" }, "中").count);
    const found = s.search(.{ .test_id = "editor", .on_row = "b" }, "中");
    try std.testing.expectEqual(@as(usize, 1), found.count);
    const hit = found.first.?;
    try std.testing.expectEqual(@as(usize, 2), hit.width);
    try std.testing.expectEqualStrings("\x1b[<2;11;2M\x1b[<2;11;2m", try mouse(a, .{ .kind = .click, .right_button = true }, hit));
    try std.testing.expectEqualStrings("\x1b[<0;11;2M\x1b[<32;13;2M\x1b[<0;13;2m", try mouse(a, .{ .kind = .drag }, hit));
    try std.testing.expectEqualStrings("\x1b[<35;11;2M", try mouse(a, .{ .kind = .hover }, hit));
    try std.testing.expectEqualStrings("\x1b[<65;11;2M\x1b[<65;11;2M", try mouse(a, .{ .kind = .scroll, .direction = "down", .count = 2 }, hit));
}

test "SCM metadata sections isolate groups, graph and input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Terminal = .{};
    try t.init(std.testing.allocator, std.testing.io, 36, 16);
    defer t.deinit();
    t.feed("  ╭──────────────────────╮╭────────╮\r\n" ++
        "  │ Source Control       ││same.txt│\r\n" ++
        "  │ ▾ Changes            ││        │\r\n" ++
        "  │   Message            ││        │\r\n" ++
        "  │   ✓ Commit           ││        │\r\n" ++
        "  │ ▾ Staged Changes  1  ││        │\r\n" ++
        "  │   same.txt           ││        │\r\n" ++
        "  │ ▾ Changes         1  ││        │\r\n" ++
        "  │   same.txt           ││        │\r\n" ++
        "  │ ▸ Merge Changes   1  ││        │\r\n" ++
        "  │ ▾ Untracked Chang… 1 ││        │\r\n" ++
        "  │   new.txt            ││        │\r\n" ++
        "  │ ▾ Graph              ││        │\r\n" ++
        "  │   same.txt           ││        │\r\n" ++
        "  ╰──────────────────────╯╰────────╯");
    t.feed("\x1b]777;minecode-testids;[[" ++
        "\"sidepanel.scm\",3,1,25,14]," ++
        "[\"sidepanel.scm.staged\",3,5,25,7]," ++
        "[\"sidepanel.scm.changes\",3,7,25,9]," ++
        "[\"sidepanel.scm.input\",3,3,25,4]," ++
        "[\"sidepanel.scm.untracked\",3,10,25,12]," ++
        "[\"sidepanel.scm.graph\",3,12,25,14]" ++
        "]\x07");
    const s = try t.frame(a);
    try std.testing.expectEqual(@as(usize, 3), s.search(.{ .test_id = "sidepanel.scm" }, "same.txt").count);
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "sidepanel.scm.staged" }, "same.txt").count);
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "sidepanel.scm.changes" }, "same.txt").count);
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "sidepanel.scm.input" }, "Message").count);
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "sidepanel.scm.untracked" }, "new.txt").count);
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "sidepanel.scm.graph" }, "same.txt").count);
    try std.testing.expect(!s.hasTestId("sidepanel.scm.merge"));
    try std.testing.expect(s.search(.{ .test_id = "sidepanel.scm.input" }, "Commit").first == null);
    t.feed("\x1b]777;minecode-testids;[[\"sidebar\",3,1,25,14]]\x07");
    t.feed("\x1b[2;5HExplorer      ");
    try std.testing.expect(!(try t.frame(a)).hasTestId("sidepanel.scm"));
}

test "an empty picker has no picker test id while its results are loading" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var t: Terminal = .{};
    try t.init(std.testing.allocator, std.testing.io, 12, 5);
    defer t.deinit();
    t.feed("  ╭──────╮\r\n  │query │\r\n  ╰──────╯");
    t.feed("\x1b]777;minecode-testids;[[\"quick-input\",2,0,10,3],[\"picker-input\",3,1,9,2]]\x07");
    const s = try t.frame(arena.allocator());
    try std.testing.expect(s.hasTestId("picker-input"));
    try std.testing.expect(!s.hasTestId("picker"));
}

test "panel and editor test ids search their metadata sections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Terminal = .{};
    try t.init(std.testing.allocator, std.testing.io, 24, 7);
    defer t.deinit();
    t.feed("  ╭──────╮╭────────────╮\r\n" ++
        "  │side  ││editor      │\r\n" ++
        "  │      │╰────────────╯\r\n" ++
        "  │      │╭────────────╮\r\n" ++
        "  │      ││Output      │\r\n" ++
        "  │      ││Tasks       │\r\n" ++
        "  ╰──────╯╰────────────╯");
    t.feed("\x1b]777;minecode-testids;[[" ++
        "\"sidebar\",3,1,9,7]," ++
        "[\"editor\",11,1,23,3]," ++
        "[\"panel\",11,4,23,6]" ++
        "]\x07");
    const s = try t.frame(a);
    try std.testing.expect(s.search(.{ .test_id = "panel" }, "Output").count > 0);
    try std.testing.expect(s.search(.{ .test_id = "panel" }, "Tasks").count > 0);
    try std.testing.expectEqual(@as(usize, 0), s.search(.{ .test_id = "panel" }, "editor").count);
    try std.testing.expect(s.search(.{ .test_id = "editor" }, "editor").count > 0);
    try std.testing.expectEqual(@as(usize, 0), s.search(.{ .test_id = "editor" }, "Output").count);
    try std.testing.expect(s.search(.{ .test_id = "sidebar" }, "side").count > 0);

    t.feed("\x1b]777;minecode-testids;[[\"sidebar\",3,1,9,7],[\"editor\",11,1,23,7]]\x07");
    t.feed("\x1b[2J\x1b[H" ++
        "  ╭──────╮╭────────────╮\r\n" ++
        "  │side  ││editor      │\r\n" ++
        "  │      ││            │\r\n" ++
        "  │      ││            │\r\n" ++
        "  │      ││            │\r\n" ++
        "  │      ││            │\r\n" ++
        "  ╰──────╯╰────────────╯");
    try std.testing.expect(!(try t.frame(a)).hasTestId("panel"));
}

test "locator metadata handles chunk splits, duplicate merging, clearing and errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Terminal = .{};
    try t.init(std.testing.allocator, std.testing.io, 12, 4);
    defer t.deinit();
    t.feed("  abcd\r\n  efgh\r\n  ijkl\r\n");
    const marker = "\x1b]777;minecode-testids;" ++
        "[[\"rows\",2,0,6,1],[\"rows\",2,1,6,2],[\"rows\",8,0,10,1],[\"rows\",2,1,6,2],[\"other\",2,2,6,3]]\x07";
    t.feed(marker[0..17]);
    t.feed(marker[17 .. marker.len - 4]);
    t.feed(marker[marker.len - 4 ..]);
    const s = try t.frame(a);
    try std.testing.expect(s.hasTestId("rows"));
    try std.testing.expect(s.hasTestId("other"));
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "rows" }, "abcd").count);
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "rows" }, "efgh").count);
    try std.testing.expectEqual(@as(usize, 0), s.search(.{ .test_id = "rows" }, "ijkl").count);
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "rows", .row_number = 2 }, "efgh").count);
    try std.testing.expectEqual(@as(usize, 0), s.search(.{ .test_id = "rows", .row_number = 1 }, "ijkl").count);
    try std.testing.expectEqual(@as(usize, 1), s.search(.{ .test_id = "other" }, "ijkl").count);
    const table = s.locators.?;
    const rects = table.lookup("rows").?;
    try std.testing.expectEqual(@as(usize, 2), rects.len);
    try std.testing.expectEqual(LocatorRect{ .x = 2, .y = 0, .right = 6, .bottom = 2 }, rects[0]);
    try std.testing.expectEqual(LocatorRect{ .x = 8, .y = 0, .right = 10, .bottom = 1 }, rects[1]);

    t.feed("\x1b]777;minecode-testids;[]\x07");
    const cleared = try t.frame(a);
    try std.testing.expect(!cleared.hasTestId("rows"));
    try std.testing.expect(!cleared.hasTestId("other"));

    t.feed("\x1b]777;minecode-testids;[[\"bad\",1]]\x07");
    try std.testing.expectError(error.InvalidLocatorMetadata, t.frame(a));
}

test "snapshotAnsi ignores invisible foreground styling on unlined spaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t1: Terminal = .{};
    try t1.init(std.testing.allocator, std.testing.io, 10, 1);
    defer t1.deinit();
    t1.feed("\x1b[0;38;2;204;204;204;48;2;25;26;27m \x1b[0;1;38;2;191;191;191;48;2;25;26;27mA \x1b[0m");

    var t2: Terminal = .{};
    try t2.init(std.testing.allocator, std.testing.io, 10, 1);
    defer t2.deinit();
    t2.feed("\x1b[0;38;2;42;43;44;48;2;25;26;27m \x1b[0;1;38;2;191;191;191;48;2;25;26;27mA\x1b[0;38;2;140;140;140;48;2;25;26;27m \x1b[0m");

    const s1 = try (try t1.frame(a)).snapshotAnsi(a, &.{});
    const s2 = try (try t2.frame(a)).snapshotAnsi(a, &.{});
    try std.testing.expectEqualStrings(s1, s2);
    try std.testing.expectEqualStrings(
        "\x1b[0;48;2;25;26;27m \x1b[0;1;38;2;191;191;191;48;2;25;26;27mA\x1b[0m\n",
        s1,
    );
}
