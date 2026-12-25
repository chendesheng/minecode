//! Terminal image rendering through the kitty graphics protocol.
//!
//! Images are placed with the protocol's *Unicode placeholders*: an image is
//! transmitted once (PNG, or raw RGBA when a decoded image cannot be encoded as
//! PNG), GIFs update the root in place with `a=f,r=1`, and a
//! virtual placement declares the `columns x rows` grid. Each cell
//! of that grid is then an ordinary text cell containing `U+10EEEE` followed by
//! one combining diacritic for the row and one for the column; the foreground
//! color carries the 24-bit image id. Because the placeholder is normal text,
//! it moves with the cell grid when the application scrolls or repaints, and
//! the existing frame diff can compare it with `CellGrid.sameCell`.
//!
//! This module owns the wire format and the terminal capability probe. File
//! reading and decoding live in the workbench media-preview code; the host owns
//! when to transmit/place/delete and the lifecycle of its image ids.
//!
//! The protocol requires a truecolor foreground color, so placeholders are only
//! useful when the host encodes frames with `ColorDepth.rgb`. Terminals that do
//! not answer the graphics query keep the caller's text fallback.

const std = @import("std");
const http_cache = @import("../net/http_cache.zig");
const cell = @import("../render/cell.zig");
const cell_border = @import("../render/cell_border.zig");
const style = @import("../style/style.zig");

const CellGrid = cell.CellGrid;

pub const Capability = enum { none, unicode_placeholders };

/// The protocol reserves 24 bits for the image id because it is encoded in the
/// placeholder's foreground color.
pub const max_image_id: u32 = 0xFFFFFF;

/// The diacritic table has 297 entries; a placement grid larger than that cannot
/// be addressed and callers cap their rendered size to this value.
pub const max_grid_index: usize = 296;
/// Maximum number of layout cells addressable along either axis of a single
/// placed image on the terminal backend.
pub const max_grid_cells: usize = max_grid_index + 1;

/// Measured terminal cell size. Only terminals that omit pixel geometry
/// need the fallback. Inline line heights are computed from the contents.
pub const CellSize = struct {
    width_px: usize,
    height_px: usize,
};

pub const fallback_cell_size = CellSize{ .width_px = 8, .height_px = 16 };

/// The cell grid an image occupies after being fitted into available columns.
pub const FittedCells = struct { width: usize, height: usize };

/// The placement rule for an image shown in a cell grid: the natural size
/// rounded up to cells, capped at the available width, with the aspect ratio
/// preserved and the placeholder grid limit applied. Consumers that reserve
/// rows for an `img` element use this so their grid matches the element's.
pub fn fitCells(
    width_px: usize,
    height_px: usize,
    cell_width_px: usize,
    cell_height_px: usize,
    available_cols: usize,
) FittedCells {
    return SizeHints.fit(.{}, width_px, height_px, .{ .width_px = cell_width_px, .height_px = cell_height_px }, available_cols);
}

/// Author-specified pixel sizes of a replaced element. Resolve its auto axis
/// from the decoded ratio before rounding either axis to terminal cells.
/// Rounding the width first would stretch a small icon into an extra row.
pub const SizeHints = struct {
    width_px: ?usize = null,
    height_px: ?usize = null,

    pub fn fit(
        self: SizeHints,
        width_px: usize,
        height_px: usize,
        cell_size: CellSize,
        available_cols: usize,
    ) FittedCells {
        if (self.width_px == 0 or self.height_px == 0) return .{ .width = 0, .height = 0 };
        const cell_w: f64 = @floatFromInt(@max(cell_size.width_px, 1));
        const cell_h: f64 = @floatFromInt(@max(cell_size.height_px, 1));
        const natural_w: f64 = @floatFromInt(@max(width_px, 1));
        const natural_h: f64 = @floatFromInt(@max(height_px, 1));
        const h: f64 = if (self.height_px) |height| @floatFromInt(height) else natural_h;
        const w: f64 = if (self.width_px) |width| @floatFromInt(width) else h * natural_w / natural_h;
        const max_cols = std.math.clamp(available_cols, 1, max_grid_index + 1);
        const used_w = @min(w, @as(f64, @floatFromInt(max_cols)) * cell_w);
        const used_h = if (self.height_px != null) h * (used_w / w) else used_w * natural_h / natural_w;
        return .{
            .width = @intFromFloat(@max(1, @ceil(used_w / cell_w))),
            .height = @intFromFloat(std.math.clamp(@ceil(used_h / cell_h), 1, @as(f64, @floatFromInt(max_grid_index + 1)))),
        };
    }
};

pub const placeholder_codepoint: u21 = 0x10EEEE;

/// Combining marks used to encode a row/column index. The list is the kitty
/// project's `gen/rowcolumn-diacritics.txt` (Unicode 6.0 combining marks of
/// combining class 230, with normalization-fusing characters removed). Index 0
/// is `U+0305`, index 1 is `U+030D`, and so on.
pub const rowcolumn_diacritics = [_]u21{
    0x0305,  0x030D,  0x030E,  0x0310,  0x0312,  0x033D,  0x033E,  0x033F,
    0x0346,  0x034A,  0x034B,  0x034C,  0x0350,  0x0351,  0x0352,  0x0357,
    0x035B,  0x0363,  0x0364,  0x0365,  0x0366,  0x0367,  0x0368,  0x0369,
    0x036A,  0x036B,  0x036C,  0x036D,  0x036E,  0x036F,  0x0483,  0x0484,
    0x0485,  0x0486,  0x0487,  0x0592,  0x0593,  0x0594,  0x0595,  0x0597,
    0x0598,  0x0599,  0x059C,  0x059D,  0x059E,  0x059F,  0x05A0,  0x05A1,
    0x05A8,  0x05A9,  0x05AB,  0x05AC,  0x05AF,  0x05C4,  0x0610,  0x0611,
    0x0612,  0x0613,  0x0614,  0x0615,  0x0616,  0x0617,  0x0657,  0x0658,
    0x0659,  0x065A,  0x065B,  0x065D,  0x065E,  0x06D6,  0x06D7,  0x06D8,
    0x06D9,  0x06DA,  0x06DB,  0x06DC,  0x06DF,  0x06E0,  0x06E1,  0x06E2,
    0x06E4,  0x06E7,  0x06E8,  0x06EB,  0x06EC,  0x0730,  0x0732,  0x0733,
    0x0735,  0x0736,  0x073A,  0x073D,  0x073F,  0x0740,  0x0741,  0x0743,
    0x0745,  0x0747,  0x0749,  0x074A,  0x07EB,  0x07EC,  0x07ED,  0x07EE,
    0x07EF,  0x07F0,  0x07F1,  0x07F3,  0x0816,  0x0817,  0x0818,  0x0819,
    0x081B,  0x081C,  0x081D,  0x081E,  0x081F,  0x0820,  0x0821,  0x0822,
    0x0823,  0x0825,  0x0826,  0x0827,  0x0829,  0x082A,  0x082B,  0x082C,
    0x082D,  0x0951,  0x0953,  0x0954,  0x0F82,  0x0F83,  0x0F86,  0x0F87,
    0x135D,  0x135E,  0x135F,  0x17DD,  0x193A,  0x1A17,  0x1A75,  0x1A76,
    0x1A77,  0x1A78,  0x1A79,  0x1A7A,  0x1A7B,  0x1A7C,  0x1B6B,  0x1B6D,
    0x1B6E,  0x1B6F,  0x1B70,  0x1B71,  0x1B72,  0x1B73,  0x1CD0,  0x1CD1,
    0x1CD2,  0x1CDA,  0x1CDB,  0x1CE0,  0x1DC0,  0x1DC1,  0x1DC3,  0x1DC4,
    0x1DC5,  0x1DC6,  0x1DC7,  0x1DC8,  0x1DC9,  0x1DCB,  0x1DCC,  0x1DD1,
    0x1DD2,  0x1DD3,  0x1DD4,  0x1DD5,  0x1DD6,  0x1DD7,  0x1DD8,  0x1DD9,
    0x1DDA,  0x1DDB,  0x1DDC,  0x1DDD,  0x1DDE,  0x1DDF,  0x1DE0,  0x1DE1,
    0x1DE2,  0x1DE3,  0x1DE4,  0x1DE5,  0x1DE6,  0x1DFE,  0x20D0,  0x20D1,
    0x20D4,  0x20D5,  0x20D6,  0x20D7,  0x20DB,  0x20DC,  0x20E1,  0x20E7,
    0x20E9,  0x20F0,  0x2CEF,  0x2CF0,  0x2CF1,  0x2DE0,  0x2DE1,  0x2DE2,
    0x2DE3,  0x2DE4,  0x2DE5,  0x2DE6,  0x2DE7,  0x2DE8,  0x2DE9,  0x2DEA,
    0x2DEB,  0x2DEC,  0x2DED,  0x2DEE,  0x2DEF,  0x2DF0,  0x2DF1,  0x2DF2,
    0x2DF3,  0x2DF4,  0x2DF5,  0x2DF6,  0x2DF7,  0x2DF8,  0x2DF9,  0x2DFA,
    0x2DFB,  0x2DFC,  0x2DFD,  0x2DFE,  0x2DFF,  0xA66F,  0xA67C,  0xA67D,
    0xA6F0,  0xA6F1,  0xA8E0,  0xA8E1,  0xA8E2,  0xA8E3,  0xA8E4,  0xA8E5,
    0xA8E6,  0xA8E7,  0xA8E8,  0xA8E9,  0xA8EA,  0xA8EB,  0xA8EC,  0xA8ED,
    0xA8EE,  0xA8EF,  0xA8F0,  0xA8F1,  0xAAB0,  0xAAB2,  0xAAB3,  0xAAB7,
    0xAAB8,  0xAABE,  0xAABF,  0xAAC1,  0xFE20,  0xFE21,  0xFE22,  0xFE23,
    0xFE24,  0xFE25,  0xFE26,  0x10A0F, 0x10A38, 0x1D185, 0x1D186, 0x1D187,
    0x1D188, 0x1D189, 0x1D1AA, 0x1D1AB, 0x1D1AC, 0x1D1AD, 0x1D242, 0x1D243,
    0x1D244,
};

/// The kitty graphics capability query (a 1x1 RGB query) and an optional
/// feature query asking whether the `T` action supports Unicode placeholders.
pub const graphics_query = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\";
pub const feature_query = "\x1b_Ga=q,i=32,e=T,U=1\x1b\\";
const da1 = "\x1b[c";
pub const probe_timeout_ms: i64 = 250;

const EncodedCodepoint = struct {
    bytes: [4]u8,
    len: u3,
};

fn encodeComptime(comptime cp: u21) EncodedCodepoint {
    var bytes: [4]u8 = .{ 0, 0, 0, 0 };
    const len = std.unicode.utf8Encode(cp, &bytes) catch unreachable;
    return .{ .bytes = bytes, .len = len };
}

const placeholder_utf8: EncodedCodepoint = encodeComptime(placeholder_codepoint);

/// Pre-encoded UTF-8 bytes for all 297 row/column diacritics so painting
/// placeholder grids never invokes runtime `utf8Encode`.
const diacritic_utf8: [rowcolumn_diacritics.len]EncodedCodepoint = blk: {
    @setEvalBranchQuota(10_000);
    var table: [rowcolumn_diacritics.len]EncodedCodepoint = undefined;
    for (rowcolumn_diacritics, 0..) |cp, index| {
        table[index] = encodeComptime(cp);
    }
    break :blk table;
};

/// Writes the placeholder grapheme for one image cell. Indices outside the
/// diacritic table are clamped; callers cap placement grids at
/// `max_grid_index + 1` cells.
pub fn placeholderText(buffer: *[12]u8, image_row: usize, image_col: usize) []const u8 {
    const row = diacritic_utf8[@min(image_row, max_grid_index)];
    const col = diacritic_utf8[@min(image_col, max_grid_index)];
    var length: usize = 0;
    @memcpy(buffer[length .. length + placeholder_utf8.len], placeholder_utf8.bytes[0..placeholder_utf8.len]);
    length += placeholder_utf8.len;
    @memcpy(buffer[length .. length + row.len], row.bytes[0..row.len]);
    length += row.len;
    @memcpy(buffer[length .. length + col.len], col.bytes[0..col.len]);
    length += col.len;
    return buffer[0..length];
}

/// Publishes one cell of a virtual image placement into the cell grid. The cell
/// is a normal one-cell grapheme; its foreground color is the image id, which
/// is what the terminal uses to find the image.
pub fn putPlaceholder(
    grid: *CellGrid,
    col: usize,
    row: usize,
    image_id: u32,
    image_row: usize,
    image_col: usize,
) !void {
    return putPlaceholderWithBackground(grid, col, row, image_id, image_row, image_col, 0);
}

/// As `putPlaceholder`, but gives the cell a background color. Kitty treats
/// the placeholder's background as the image background behind transparent
/// pixels, so views pass their pane background here.
pub fn putPlaceholderWithBackground(
    grid: *CellGrid,
    col: usize,
    row: usize,
    image_id: u32,
    image_row: usize,
    image_col: usize,
    background: u32,
) !void {
    if (image_id == 0 or image_id > max_image_id) return;
    var buffer: [12]u8 = undefined;
    const text = placeholderText(&buffer, image_row, image_col);
    const color = style.Color{
        .r = @intCast((image_id >> 16) & 0xFF),
        .g = @intCast((image_id >> 8) & 0xFF),
        .b = @intCast(image_id & 0xFF),
    };
    try grid.putGraphemeKnownFirst(col, row, placeholder_codepoint, text, 1, .{ .fg = cell.packColor(color), .bg = background });
}

/// Host I/O for the capability probe; the shape matches
/// `cell_border.ProbeHost` so the app can pass the same adapter.
pub const ProbeHost = struct {
    context: *anyopaque,
    poll: *const fn (context: *anyopaque, timeout_ms: i32) anyerror!bool,
    read: *const fn (context: *anyopaque, allocator: std.mem.Allocator, buffer: *std.ArrayList(u8)) anyerror!void,
};

pub const ProbeResult = struct {
    capability: Capability = .none,
    graphics_ok: bool = false,
    /// The terminal answered the feature query (present but possibly without
    /// the `U=1` key).
    feature_ok: bool = false,
    /// Bytes read while probing. The caller feeds them through the normal input
    /// decoder, which swallows the replies, so a key typed during startup is not
    /// lost.
    leftover: ?[]u8 = null,

    pub fn deinit(self: *const ProbeResult, allocator: std.mem.Allocator) void {
        if (self.leftover) |bytes| allocator.free(bytes);
    }
};

/// Writes the kitty graphics and feature queries without DA1 or flushing, so a
/// host can pipeline them with other startup queries under one DA1 sentinel.
pub fn writeQueries(out: *std.Io.Writer) !void {
    try out.writeAll(graphics_query);
    try out.writeAll(feature_query);
}

/// Parses kitty graphics capability replies from a raw terminal reply buffer
/// without duplicating `leftover`.
pub fn parseProbeReply(input: []const u8, placeholders_hint: bool) ProbeResult {
    const graphics_ok = kittyReplyOk(input, 31);
    const feature_ok = kittyReplyOk(input, 32);
    const feature_placeholders = feature_ok and featureReplyHasPlaceholders(input, 32);
    const capability: Capability = if (!graphics_ok)
        .none
    else if (feature_placeholders or placeholders_hint)
        .unicode_placeholders
    else
        .none;

    return .{
        .capability = capability,
        .graphics_ok = graphics_ok,
        .feature_ok = feature_ok,
        .leftover = null,
    };
}

/// Sends the graphics query, the feature query and DA1, then reads replies
/// until DA1 (or the timeout). `placeholders_hint` lets the host enable
/// Unicode placeholders for terminals known to implement them but too old for
/// the feature query (kitty before 0.50 and current Ghostty fall in this
/// group).
pub fn probe(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    host: ProbeHost,
    placeholders_hint: bool,
) !ProbeResult {
    try writeQueries(out);
    try out.writeAll(da1);
    try out.flush();

    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);

    const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + probe_timeout_ms;
    while (true) {
        const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        if (now >= deadline) break;
        const remaining: i32 = @intCast(@min(deadline - now, probe_timeout_ms));
        if (!try host.poll(host.context, remaining)) break;
        const before = buffer.items.len;
        try host.read(host.context, allocator, &buffer);
        if (buffer.items.len == before) break;
        if (cell_border.containsDa1(buffer.items)) break;
    }

    var result = parseProbeReply(buffer.items, placeholders_hint);
    result.leftover = if (buffer.items.len == 0) null else try allocator.dupe(u8, buffer.items);
    return result;
}

/// Finds an APC graphics reply `ESC _ G...` with `i=<id>` whose message is
/// `OK`.
fn kittyReplyOk(input: []const u8, id: u32) bool {
    var index: usize = 0;
    while (index + 3 < input.len) : (index += 1) {
        if (input[index] != 0x1B or input[index + 1] != '_' or input[index + 2] != 'G') continue;
        const end = replyEnd(input, index + 3) orelse continue;
        const body = input[index + 3 .. end];
        const semicolon = std.mem.indexOfScalar(u8, body, ';') orelse {
            index = end;
            continue;
        };
        if (!controlHasId(body[0..semicolon], id)) {
            index = end;
            continue;
        }
        if (std.mem.eql(u8, body[semicolon + 1 ..], "OK")) return true;
        index = end;
    }
    return false;
}

fn featureReplyHasPlaceholders(input: []const u8, id: u32) bool {
    var index: usize = 0;
    while (index + 3 < input.len) : (index += 1) {
        if (input[index] != 0x1B or input[index + 1] != '_' or input[index + 2] != 'G') continue;
        const end = replyEnd(input, index + 3) orelse continue;
        const body = input[index + 3 .. end];
        const semicolon = std.mem.indexOfScalar(u8, body, ';') orelse {
            index = end;
            continue;
        };
        const control = body[0..semicolon];
        if (!controlHasId(control, id)) {
            index = end;
            continue;
        }
        var fields = std.mem.splitScalar(u8, control, ',');
        var has_u1 = false;
        while (fields.next()) |field| {
            if (std.mem.eql(u8, field, "U=1")) has_u1 = true;
        }
        if (has_u1) return true;
        index = end;
    }
    return false;
}

fn replyEnd(input: []const u8, start: usize) ?usize {
    var index = start;
    while (index < input.len) : (index += 1) {
        if (input[index] == 0x9C) return index;
        if (input[index] == 0x1B and index + 1 < input.len and input[index + 1] == '\\') return index;
    }
    return null;
}

fn controlHasId(control: []const u8, id: u32) bool {
    var fields = std.mem.splitScalar(u8, control, ',');
    while (fields.next()) |field| {
        if (!std.mem.startsWith(u8, field, "i=")) continue;
        const value = std.fmt.parseUnsigned(u32, field[2..], 10) catch continue;
        if (value == id) return true;
    }
    return false;
}

/// Like a device-scale change in WebKit, changing physical cell metrics
/// affects intrinsic image layout even when the viewport stays the same size.
/// The terminal can also gain or lose graphics support at probe completion.
/// Listeners are embedded in their owners and run on the document thread.
pub const RuntimeListener = struct {
    runtime: ?*Runtime = null,
    node: std.DoublyLinkedList.Node = .{},
    changed: *const fn (*RuntimeListener) void,
    /// Release borrowed runtime resources before automatic detachment.
    will_destroy: ?*const fn (*RuntimeListener) void = null,

    pub fn attach(self: *RuntimeListener, runtime: ?*Runtime) void {
        if (self.runtime == runtime) return;
        if (self.runtime) |old| {
            var cursor = old.delivery;
            while (cursor) |current| : (cursor = current.previous) {
                if (current.next == &self.node) current.next = self.node.next;
            }
            old.listeners.remove(&self.node);
        }
        self.runtime = runtime;
        if (runtime) |target| target.listeners.prepend(&self.node);
    }
};

/// The document and embedded Markdown panes can have separate stores.
/// Both paint placeholders using ids from this window's runtime.
pub const AnimationClient = struct {
    node: std.DoublyLinkedList.Node = .{},
    visible: bool = false,
    queued: bool = false,
    output_node: std.DoublyLinkedList.Node = .{},
    presented: *const fn (*AnimationClient) void,
};

/// Terminal image output state. A host owns one runtime and flushes it into the
/// output stream before painting the frame body, so pending transmissions and
/// virtual placements are known to the terminal before placeholder cells arrive.
pub const Runtime = struct {
    allocator: std.mem.Allocator,
    protocol: Capability = .none,
    cell_width_px: usize = fallback_cell_size.width_px,
    cell_height_px: usize = fallback_cell_size.height_px,
    next_id: u32 = 1,
    pending: std.ArrayList(u8) = .empty,
    /// HTTP responses for remote image sources, shared by every image store
    /// using this runtime and created lazily when the first remote source loads.
    http_cache: ?*http_cache.Cache = null,
    listeners: std.DoublyLinkedList = .{},
    animations: std.AutoHashMapUnmanaged(u32, *AnimationClient) = .empty,
    visible: std.DoublyLinkedList = .{},
    queued: std.DoublyLinkedList = .{},
    delivery: ?*Delivery = null,

    const Delivery = struct {
        next: ?*std.DoublyLinkedList.Node,
        previous: ?*Delivery,
    };

    // Prepending excludes new listeners from the current notification.
    // Detaching advances any live cursor pointing at the removed node.
    fn notifyChanged(self: *Runtime) void {
        var delivery = Delivery{ .next = self.listeners.first, .previous = self.delivery };
        self.delivery = &delivery;
        defer self.delivery = delivery.previous;
        while (delivery.next) |node| {
            delivery.next = node.next;
            const listener: *RuntimeListener = @fieldParentPtr("node", node);
            listener.changed(listener);
        }
    }

    pub fn init(allocator: std.mem.Allocator) Runtime {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Runtime) void {
        while (self.listeners.first) |node| {
            const listener: *RuntimeListener = @fieldParentPtr("node", node);
            if (listener.will_destroy) |release| release(listener);
            listener.attach(null);
        }
        self.beginPaint();
        while (self.queued.popFirst()) |node| {
            const client: *AnimationClient = @fieldParentPtr("output_node", node);
            client.queued = false;
        }
        self.animations.deinit(self.allocator);
        if (self.http_cache) |cache| cache.deinit();
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    /// Publishes a candidate HTTP cache on this runtime. Remote image loads
    /// run concurrently and may each create a candidate; exactly one is kept
    /// and the losers are destroyed here.
    pub fn publishHttpCache(self: *Runtime, candidate: *http_cache.Cache) *http_cache.Cache {
        const previous = @cmpxchgStrong(
            ?*http_cache.Cache,
            &self.http_cache,
            @as(?*http_cache.Cache, null),
            @as(?*http_cache.Cache, candidate),
            .acq_rel,
            .acquire,
        );
        if (previous) |cache| {
            candidate.deinit();
            return cache.?;
        }
        return candidate;
    }

    pub fn enabled(self: *const Runtime) bool {
        return self.protocol != .none;
    }

    pub fn hasPending(self: *const Runtime) bool {
        return self.pending.items.len != 0;
    }

    pub fn setProtocol(self: *Runtime, protocol: Capability) void {
        if (self.protocol == protocol) return;
        self.protocol = protocol;
        // Pending image commands belong to the old capability; drop them.
        self.pending.clearRetainingCapacity();
        self.notifyChanged();
    }

    pub fn cellSize(self: *const Runtime) CellSize {
        return .{ .width_px = self.cell_width_px, .height_px = self.cell_height_px };
    }

    pub fn setCellSize(self: *Runtime, width_px: usize, height_px: usize) void {
        const width = if (width_px > 0) width_px else self.cell_width_px;
        const height = if (height_px > 0) height_px else self.cell_height_px;
        if (self.cell_width_px == width and self.cell_height_px == height) return;
        self.cell_width_px = width;
        self.cell_height_px = height;
        self.notifyChanged();
    }

    pub fn allocId(self: *Runtime) u32 {
        const id = self.next_id;
        self.next_id = if (self.next_id >= max_image_id) 1 else self.next_id + 1;
        return id;
    }

    /// Queues a PNG image transmission. The grid placement is separate so a
    /// view can change its rendered size without resending the pixels.
    pub fn transmitPng(self: *Runtime, image_id: u32, bytes: []const u8) !void {
        if (!self.enabled() or image_id == 0 or bytes.len == 0) return;
        try self.transmit(image_id, "f=100", bytes);
    }

    /// Queues an animation frame (frame 2 and later) for an existing image.
    /// `delay_ms` is the display gap before the next frame is shown. The
    /// root frame is uploaded with `transmitPng`/`transmitRgba` and its gap is
    /// set by `startAnimation`.
    pub fn transmitPngFrame(self: *Runtime, image_id: u32, bytes: []const u8, delay_ms: u32) !void {
        if (!self.enabled() or image_id == 0 or bytes.len == 0) return;
        var description: [48]u8 = undefined;
        const text = try std.fmt.bufPrint(&description, "f=100,z={d}", .{delay_ms});
        try self.transmitAnimationFrame(image_id, text, bytes);
    }

    pub fn untrackAnimation(self: *Runtime, image_id: u32) void {
        const item = self.animations.fetchRemove(image_id) orelse return;
        const client = item.value;
        if (client.visible) self.visible.remove(&client.node);
        if (client.queued) self.queued.remove(&client.output_node);
        client.queued = false;
        client.visible = false;
    }

    /// Only images intersecting the new paint clip can continue animating.
    pub fn beginPaint(self: *Runtime) void {
        while (self.visible.popFirst()) |node| {
            const client: *AnimationClient = @fieldParentPtr("node", node);
            client.visible = false;
        }
    }

    pub fn paintedImage(self: *Runtime, image_id: u32) void {
        const client = self.animations.get(image_id) orelse return;
        if (client.visible) return;
        client.visible = true;
        self.visible.append(&client.node);
        if (!client.queued) client.presented(client);
    }

    /// Allow at most one pending frame per source, even if the host is
    /// delayed or blocked writing to the terminal.
    pub fn afterFlush(self: *Runtime, client: *AnimationClient) void {
        std.debug.assert(!client.queued);
        client.queued = true;
        self.queued.append(&client.output_node);
    }

    /// Edit the single displayed canvas. Omitting r would allocate a full
    /// canvas per patch in Ghostty. X=1 also replaces transparent pixels.
    pub fn updatePng(self: *Runtime, image_id: u32, bytes: []const u8, x: usize, y: usize) !void {
        if (!self.enabled() or image_id == 0 or bytes.len == 0) return;
        var description: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&description, "f=100,r=1,x={d},y={d},X=1", .{ x, y });
        try self.transmitAnimationFrame(image_id, text, bytes);
    }

    pub fn updateRgba(self: *Runtime, image_id: u32, width: usize, height: usize, pixels: []const u8) !void {
        if (!self.enabled() or image_id == 0 or pixels.len == 0) return;
        var description: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&description, "f=32,s={d},v={d},r=1,X=1", .{ width, height });
        try self.transmitAnimationFrame(image_id, text, pixels);
    }

    pub fn transmitRgba(
        self: *Runtime,
        image_id: u32,
        width: usize,
        height: usize,
        pixels: []const u8,
    ) !void {
        if (!self.enabled() or image_id == 0 or pixels.len == 0) return;
        var control: [48]u8 = undefined;
        const description = try std.fmt.bufPrint(&control, "f=32,s={d},v={d}", .{ width, height });
        try self.transmit(image_id, description, pixels);
    }

    pub fn transmitRgbaFrame(
        self: *Runtime,
        image_id: u32,
        width: usize,
        height: usize,
        pixels: []const u8,
        delay_ms: u32,
    ) !void {
        if (!self.enabled() or image_id == 0 or pixels.len == 0) return;
        var description: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&description, "f=32,s={d},v={d},z={d}", .{ width, height, delay_ms });
        try self.transmitAnimationFrame(image_id, text, pixels);
    }

    /// Sets the root frame's display gap and starts terminal-driven animation.
    /// `iterations` follows GIF semantics: 0 loops forever, 1 plays once and
    /// N plays N times. The protocol encodes an infinite loop as `v=1` and a
    /// finite playback count as `v=plays+1`.
    pub fn startAnimation(self: *Runtime, image_id: u32, root_delay_ms: u32, iterations: u32) !void {
        if (!self.enabled() or image_id == 0) return;
        const loop_value: u64 = if (iterations == 0)
            1
        else
            @min(@as(u64, iterations) + 1, std.math.maxInt(u32));
        var control: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&control, "a=a,i={d},r=1,z={d},s=3,v={d},q=2", .{
            image_id,
            root_delay_ms,
            loop_value,
        });
        try self.append(text, "");
    }

    /// Starts terminal-driven playback before all frames are uploaded. The
    /// terminal plays the available frames and pauses at the last received one
    /// until more `a=f` frames arrive or `startAnimation` switches to normal
    /// playback.
    pub fn startLoadingAnimation(self: *Runtime, image_id: u32, root_delay_ms: u32) !void {
        if (!self.enabled() or image_id == 0) return;
        var control: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&control, "a=a,i={d},r=1,z={d},s=2,q=2", .{
            image_id,
            root_delay_ms,
        });
        try self.append(text, "");
    }

    /// Stops playback while keeping the currently displayed frame, used when a
    /// streaming decode fails partway through.
    pub fn stopAnimation(self: *Runtime, image_id: u32) !void {
        if (!self.enabled() or image_id == 0) return;
        var control: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&control, "a=a,i={d},s=1,q=2", .{image_id});
        try self.append(text, "");
    }

    fn transmit(self: *Runtime, image_id: u32, description: []const u8, bytes: []const u8) !void {
        try self.transmitChunked(image_id, "a=t", description, bytes, null);
    }

    fn transmitAnimationFrame(self: *Runtime, image_id: u32, description: []const u8, bytes: []const u8) !void {
        try self.transmitChunked(image_id, "a=f", description, bytes, "a=f");
    }

    fn transmitChunked(
        self: *Runtime,
        image_id: u32,
        action: []const u8,
        description: []const u8,
        bytes: []const u8,
        continuation_action: ?[]const u8,
    ) !void {
        const max_raw = 3072; // 4096 base64 characters
        const chunk_count = (bytes.len + max_raw - 1) / max_raw;
        const encoded_total = std.base64.standard.Encoder.calcSize(bytes.len);
        // Reserve full transmission size upfront so `pending` does not grow
        // repeatedly across chunks.
        try self.pending.ensureUnusedCapacity(self.allocator, encoded_total + chunk_count * 64 + description.len + 48);

        var offset: usize = 0;
        var first = true;
        while (offset < bytes.len) {
            const chunk_length = @min(max_raw, bytes.len - offset);
            const more = offset + chunk_length < bytes.len;
            const chunk = bytes[offset .. offset + chunk_length];
            var encoded: [4096]u8 = undefined;
            const encoded_len = std.base64.standard.Encoder.encode(&encoded, chunk).len;
            var header: [128]u8 = undefined;
            const control = if (first)
                try std.fmt.bufPrint(&header, "{s},{s},i={d},q=2,m={d}", .{
                    action,
                    description,
                    image_id,
                    @intFromBool(more),
                })
            else if (continuation_action) |continuation|
                try std.fmt.bufPrint(&header, "{s},m={d}", .{
                    continuation,
                    @intFromBool(more),
                })
            else
                try std.fmt.bufPrint(&header, "m={d}", .{@intFromBool(more)});
            try self.append(control, encoded[0..encoded_len]);
            offset += chunk_length;
            first = false;
        }
    }

    /// Creates (or replaces) the virtual placement that maps the image to a
    /// `cols x rows` cell grid. The caller deletes the previous placement first
    /// with `removePlacement` when the size changes.
    pub fn placeVirtual(
        self: *Runtime,
        image_id: u32,
        placement_id: u32,
        cols: usize,
        rows: usize,
    ) !void {
        if (!self.enabled() or image_id == 0 or cols == 0 or rows == 0) return;
        var control: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&control, "a=p,U=1,i={d},p={d},c={d},r={d},C=1,q=2", .{
            image_id,
            placement_id,
            @min(cols, max_grid_index + 1),
            @min(rows, max_grid_index + 1),
        });
        try self.append(text, "");
    }

    pub fn removePlacement(self: *Runtime, image_id: u32, placement_id: u32) !void {
        if (!self.enabled() or image_id == 0) return;
        var control: [96]u8 = undefined;
        const text = try std.fmt.bufPrint(&control, "a=d,d=i,i={d},p={d},q=2", .{ image_id, placement_id });
        try self.append(text, "");
    }

    /// Deletes the image data and every placement that refers to it.
    pub fn deleteImage(self: *Runtime, image_id: u32) !void {
        if (!self.enabled() or image_id == 0) return;
        var control: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&control, "a=d,d=I,i={d},q=2", .{image_id});
        try self.append(text, "");
    }

    fn append(self: *Runtime, control: []const u8, payload: []const u8) !void {
        try self.pending.appendSlice(self.allocator, "\x1b_G");
        try self.pending.appendSlice(self.allocator, control);
        if (payload.len > 0) {
            try self.pending.append(self.allocator, ';');
            try self.pending.appendSlice(self.allocator, payload);
        }
        try self.pending.appendSlice(self.allocator, "\x1b\\");
    }

    pub fn flush(self: *Runtime, writer: *std.Io.Writer) !void {
        if (self.pending.items.len == 0) return;
        try writer.writeAll(self.pending.items);
        self.pending.clearRetainingCapacity();
        while (self.queued.popFirst()) |node| {
            const client: *AnimationClient = @fieldParentPtr("output_node", node);
            client.queued = false;
            client.presented(client);
        }
    }
};
