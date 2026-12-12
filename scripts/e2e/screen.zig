//! Assertions and pointer locations share the same visible VT cells. No
//! application model, view tree or internal editor state is available here.
const std = @import("std");
const support = @import("support");
const vt = support.vt;
const dsl = @import("dsl.zig");
const Str = dsl.Str;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Cell = vt.Cell;
pub const Hit = struct { x: usize, y: usize, width: usize };
const Rect = struct { x: usize, y: usize, right: usize, bottom: usize };
const Span = struct { start: usize, end: usize };
const styles = [_]Str{ "default", "blinking-block", "steady-block", "blinking-underline", "steady-underline", "blinking-bar", "steady-bar" };
pub const Terminal = struct {
    emulator: vt.TerminalEmulator = undefined,
    cursor_style: Str = "default",
    partial: usize = 0,
    digit: usize = 0,
    pub fn init(t: *Terminal, a: Allocator, io: std.Io, cols: u16, rows: u16) !void {
        try t.emulator.init(a, io, .{ .cols = cols, .rows = rows, .scrollback_lines = 0, .host = .{ .context = t } });
    }
    pub fn deinit(t: *Terminal) void {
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
        // The VT frame exports visibility and position. Track DECSCUSR, which
        // is not exported, even when a sequence spans several PTY reads.
        for (data) |c| {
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
        t.emulator.feed(data);
    }
    pub fn frame(t: *Terminal, a: Allocator) !Screen {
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
        return .{ .cols = f.cols, .rows = f.rows, .cells = cells, .offsets = offsets, .text = text.items, .cx = f.cursor_x, .cy = f.cursor_y, .visible = f.cursor_visible, .style = t.cursor_style, .held = f.held };
    }
};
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
    fn cp(s: Screen, x: usize, y: usize) u32 {
        return s.cells[y * s.cols + x].codepoint;
    }
    fn rect(s: Screen, region: dsl.Region) ?Rect {
        if (s.cols == 0 or s.rows == 0) return null;
        var r = Rect{ .x = 0, .right = s.cols, .y = 0, .bottom = s.rows };
        switch (region) {
            .screen => return r,
            .status => {
                if (s.rows < 2) return null;
                r.y = s.rows - 1;
                return r;
            },
            .picker => {
                r.x = s.cols / 2;
                while (r.x > 0 and s.cp(r.x - 1, 0) != '╭') r.x -= 1;
                if (r.x == 0) return null;
                r.right = s.cols / 2;
                while (r.right < s.cols and s.cp(r.right, 0) != '╮') r.right += 1;
                if (r.right == s.cols) return null;
                r.y = 2;
            },
            .sidebar, .editor => {
                var frames: [2]Span = undefined;
                var count: usize = 0;
                var x: usize = 0;
                while (x < s.cols) : (x += 1) {
                    if (s.cp(x, 0) != '╭') continue;
                    const start = x;
                    x += 1;
                    while (x < s.cols and s.cp(x, 0) == '─') x += 1;
                    if (x >= s.cols) break;
                    if (x == start + 1 or s.cp(x, 0) != '╮') continue;
                    if (count == 2) return null;
                    frames[count] = .{ .start = start, .end = x };
                    count += 1;
                }
                const frame = if (count == 1 and region == .editor) frames[0] else if (count == 2 and (frames[0].start == 0) != (frames[1].end + 1 == s.cols))
                    frames[@intFromBool((region == .editor) == (frames[0].start > 0))]
                else
                    return null;
                r.x = frame.start + 1;
                r.right = frame.end;
                r.y = 1;
            },
        }
        if (r.y >= s.rows or r.x >= r.right) return null;
        for (r.y..s.rows) |y| {
            if (s.cp(r.x - 1, y) == '╰' and (region == .picker or s.cp(r.right, y) == '╯')) {
                r.bottom = y;
                return r;
            }
        }
        return null;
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
    pub fn row(s: Screen, l: dsl.Locator) ?Str {
        const r = s.rect(l.region) orelse return null;
        for (r.y..r.bottom) |y| if (s.span(r, l, y)) |range| return s.bytes(range.start, range.end);
        return null;
    }
    fn column(s: Screen, range: Span, offset: usize) usize {
        var x = range.start;
        while (x < range.end and (s.offsets[x] < offset or s.cells[x].spacer)) x += 1;
        return x;
    }
    fn styled(s: Screen, start: usize, end: usize, step: dsl.Step) bool {
        for (s.cells[start..end]) |c| {
            if (c.spacer) continue;
            if (step.fg) |color| if (c.fg & 0xffffff != color) return false;
            if (step.bg) |color| if (c.bg & 0xffffff != color) return false;
        }
        return true;
    }
    const Results = struct { first: ?Hit = null, count: usize = 0, rows: usize = 0, cursor: bool = false };
    pub fn search(s: Screen, step: dsl.Step, needle: Str) Results {
        var result: Results = .{};
        const r = s.rect(step.loc.region) orelse return result;
        for (r.y..r.bottom) |y| {
            const range = s.span(r, step.loc, y) orelse continue;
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
                if (x >= end or !s.styled(x, end, step)) continue;
                const hit = Hit{ .x = x % s.cols, .y = y, .width = end - x };
                if (result.first == null) result.first = hit;
                if (s.cx == hit.x and s.cy == y) result.cursor = true;
                result.count += 1;
            }
        }
        return result;
    }
    pub fn matches(s: Screen, step: dsl.Step) bool {
        if (step.cmd == .cursor) {
            if (!s.visible) return false;
            if (step.args.len != 0) {
                const style = step.args[0][1..];
                if (!dsl.eq(style, s.style) and !(mem.findScalar(u8, style, '-') == null and mem.endsWith(u8, s.style, style))) return false;
            }
            return s.search(step, step.loc.text orelse "").cursor;
        }
        const found = s.search(step, step.args[0]);
        if (found.rows == 0) return false;
        if (step.right_of) |anchor| {
            var plain = step;
            plain.fg = null;
            plain.bg = null;
            const origin = s.search(plain, anchor).first orelse return false;
            if ((found.first orelse return false).x <= origin.x) return false;
        }
        return if (step.count) |n| found.count == n else found.count != 0;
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

pub fn mouse(a: Allocator, step: dsl.Step, hit: Hit) !Str {
    const x = hit.x + 1;
    const y = hit.y + 1;
    const fmt = std.fmt.allocPrint;
    const one = switch (step.cmd) {
        .click => blk: {
            const code: u8 = if (step.right) 2 else 0;
            break :blk try fmt(a, "\x1b[<{d};{d};{d}M\x1b[<{d};{d};{d}m", .{ code, x, y, code, x, y });
        },
        .drag => try fmt(a, "\x1b[<0;{d};{d}M\x1b[<32;{d};{d}M\x1b[<0;{d};{d}m", .{ x, y, x + hit.width, y, x + hit.width, y }),
        .hover => try fmt(a, "\x1b[<35;{d};{d}M", .{ x, y }),
        .scroll => blk: {
            const dirs = std.StaticStringMap(u8).initComptime(.{ .{ "up", 64 }, .{ "down", 65 }, .{ "left", 66 }, .{ "right", 67 } });
            break :blk try fmt(a, "\x1b[<{d};{d};{d}M", .{ dirs.get(step.args[0]).?, x, y });
        },
        else => return error.InvalidMouseCommand,
    };
    var result: std.ArrayList(u8) = .empty;
    for (0..step.count orelse 1) |_| try result.appendSlice(a, one);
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
    var step = dsl.Step{ .cmd = .screen, .source = "", .line = 1, .fg = 0x010203 };
    try std.testing.expectEqual(2, s.search(step, "Hello").first.?.x);
    step.loc.left = 2;
    try std.testing.expect(s.search(step, "中").first == null);
    t.feed("\x1b[?25l\x1b[2J");
    const cleared = try t.frame(a);
    try std.testing.expect(!cleared.visible and cleared.search(step, "Hello").first == null);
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
    var step = dsl.Step{ .cmd = .screen, .source = "", .line = 1, .bg = 0xebbc62 };
    try std.testing.expect((try t.frame(a)).search(step, "bravo").first != null);
    try std.testing.expectEqual(output.len, t.feedFrame(output, next));
    step.bg = 0x345678;
    const restored = try t.frame(a);
    try std.testing.expect(restored.visible and restored.search(step, "bravo").first != null);
}

test "mouse actions address terminal columns within the selected frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Terminal = .{};
    try t.init(std.testing.allocator, std.testing.io, 16, 5);
    defer t.deinit();
    t.feed("  ╭────╮╭──────╮\r\n  │中  ││a中 b │\r\n  ╰────╯╰──────╯");
    const s = try t.frame(a);
    var at: dsl.Location = .{};
    const steps = try dsl.parse(a,
        \\launch
        \\click .editor, on-row="b", text="中" --right
        \\drag .editor, text="中"
        \\hover .editor, text="中"
        \\scroll .editor, text="中" down 2
        \\expect screen(.sidebar, exclude-row="b") "中" --count 1
    , &at);
    try std.testing.expect(s.matches(steps[5]));
    const found = s.search(steps[1], "中");
    try std.testing.expectEqual(1, found.count);
    const hit = found.first.?;
    try std.testing.expectEqual(2, hit.width);
    try std.testing.expectEqualStrings("\x1b[<2;11;2M\x1b[<2;11;2m", try mouse(a, steps[1], hit));
    try std.testing.expectEqualStrings("\x1b[<0;11;2M\x1b[<32;13;2M\x1b[<0;13;2m", try mouse(a, steps[2], hit));
    try std.testing.expectEqualStrings("\x1b[<35;11;2M", try mouse(a, steps[3], hit));
    try std.testing.expectEqualStrings("\x1b[<65;11;2M\x1b[<65;11;2M", try mouse(a, steps[4], hit));
}
