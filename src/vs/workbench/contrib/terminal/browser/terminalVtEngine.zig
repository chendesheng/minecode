// The terminal engine adapter. VS Code's browser terminal wraps xterm.js in
// `src/vs/workbench/contrib/terminal/browser/xterm/xtermTerminal.ts`; this TUI
// uses libghostty-vt instead. The adapter owns the ghostty `Terminal`, a
// persistent `TerminalStream`, the render state and the effects that answer
// program queries. Everything version-sensitive about the ghostty Zig API is
// contained here.
//
// The CLI pins libghostty-vt in build.zig.zon. Minecode.app compiles this
// adapter into GhosttyKit and uses its own lib_vt.zig and PNG decoder.
// Only our private ABI is visible to the workbench.
//
// Kitty graphics is enabled in the pinned build. The engine supplies the PNG
// decoder (Wuffs, already linked by the kitty-graphics feature) that the
// library artifact leaves to the embedder, receives the view's cell pixel
// geometry, and exposes the render state's image placements and decoded
// pixels through the private ABI. The workbench turns those placements into
// the outer terminal's Unicode placeholder cells and kitty commands.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const root = @import("root");
const embedded = @hasDecl(root, "ghostty_vt");
const ghostty = if (embedded) root.ghostty_vt else @import("ghostty-vt");
const wuffs = @import("wuffs");
const line_data_addon = @import("xterm/lineDataEventAddon.zig");

pub const RenderState = ghostty.RenderState;
pub const Style = ghostty.Style;
pub const Terminal = ghostty.Terminal;
const TerminalStream = ghostty.TerminalStream;
// Observe the parsed VT action without a second parser or output scan. The
// wrapped terminal remains the owner of buffer state and all VT effects.
const LineHandler = struct {
    inner: TerminalStream.Handler,
    owner: *Engine,

    pub fn vt(self: *LineHandler, comptime action: ghostty.StreamAction.Tag, value: ghostty.StreamAction.Value(action)) void {
        if (action == .linefeed or action == .index or action == .next_line or (action == .cursor_pos and self.owner.line_data_cursor_moves)) {
            self.owner.emitLineData();
        }
        self.inner.vt(action, value);
    }
    pub fn vtPrintAscii(self: *LineHandler, bytes: []const u8) void {
        self.inner.vtPrintAscii(bytes);
    }
    pub fn deinit(self: *LineHandler) void {
        self.inner.deinit();
    }
};
pub const Stream = ghostty.Stream(LineHandler);
pub const Input = ghostty.input;

const abi = @import("terminal-vt");
const Colors = abi.Colors;
const Options = abi.Options;
const Host = abi.Host;
const Engine = struct {
    allocator: Allocator,
    terminal: Terminal,
    stream: Stream,
    render_state: RenderState = .empty,
    host: Host,
    cols: u16,
    rows: u16,
    /// Set while the program holds the screen with synchronized output.
    render_hold: bool = false,
    line_data_enabled: bool = false,
    line_data_cursor_moves: bool = @import("builtin").os.tag == .windows,
    /// Pixel geometry of one cell when known. Kitty graphics positioning and
    /// placeholder sizing are defined in pixels, so placements stay hidden
    /// until the view supplies it.
    cell_width_px: u32 = 0,
    cell_height_px: u32 = 0,

    /// Initializes in place. The stream handler points at `self.terminal`, so
    /// the emulator must never be moved after this call.
    pub fn init(self: *Engine, allocator: Allocator, io: Io, options: Options) !void {
        const cols = @max(options.cols, 1);
        const rows = @max(options.rows, 1);
        self.allocator = allocator;
        self.cols = cols;
        self.rows = rows;
        self.host = options.host;
        self.render_hold = false;
        self.line_data_enabled = false;
        self.line_data_cursor_moves = @import("builtin").os.tag == .windows;
        self.render_state = .empty;
        self.cell_width_px = 0;
        self.cell_height_px = 0;

        // libghostty-vt's library artifact leaves PNG decoding to the
        // embedder. Wuffs is already linked in with the kitty-graphics
        // feature, so use the same decoder the Ghostty app does.
        if (!embedded) ghostty.sys.decode_png = &decodePng;

        self.terminal = try Terminal.init(io, allocator, .{
            .cols = cols,
            .rows = rows,
            .max_scrollback_lines = if (options.has_scrollback_limit) options.scrollback_lines else null,
            // libghostty defaults to 10MB, which cannot hold even one of the
            // README screenshots (2728x1626 RGBA is ~17.7MB). Match the
            // Ghostty app's 320MB kitty image storage limit instead.
            .kitty_image_storage_limit = 320 * 1000 * 1000,
        });
        errdefer self.terminal.deinit(allocator);

        applyColors(&self.terminal, options.colors);

        var handler = self.terminal.vtHandler();
        var effects = TerminalStream.Handler.Effects.readonly;
        effects.write_pty = writePtyEffect;
        effects.bell = bellEffect;
        effects.title_changed = titleEffect;
        effects.pwd_changed = pwdEffect;
        effects.reset = resetEffect;
        effects.render_hold = renderHoldEffect;
        effects.device_attributes = deviceAttributesEffect;
        effects.color_scheme = colorSchemeEffect;
        effects.size = sizeEffect;
        handler.effects = effects;

        self.stream = Stream.init(.{ .allocator = allocator, .handler = .{ .inner = handler, .owner = self } });
    }

    pub fn deinit(self: *Engine) void {
        self.stream.deinit();
        self.render_state.deinit(self.allocator);
        self.terminal.deinit(self.allocator);
    }

    /// Feed bytes read from the pty into the persistent parser.
    pub fn feed(self: *Engine, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.stream.nextSlice(bytes);
    }

    /// Adapter for xterm's LineDataEventAddon: emit the completed logical
    /// buffer line before LF scrolls it away, unwrapping continuation rows.
    /// Only task/line listeners opt in; ordinary terminal output is unchanged.
    pub fn emitLineData(self: *Engine) void {
        if (!self.line_data_enabled) return;

        const line = line_data_addon.currentLine(&self.terminal, self.allocator) catch return;
        defer self.allocator.free(line);
        self.host.emit(.line, line);
    }

    pub fn update(self: *Engine) !void {
        if (self.render_hold) return;
        try self.render_state.update(self.allocator, &self.terminal);
    }

    pub fn cleanRenderState(self: *Engine) void {
        self.render_state.clean();
    }

    pub fn resize(self: *Engine, cols: u16, rows: u16) !void {
        try self.terminal.resize(self.allocator, .{
            .cols = @max(cols, 1),
            .rows = @max(rows, 1),
            .cell_size_px = if (self.cell_width_px > 0 and self.cell_height_px > 0)
                .{ .width = self.cell_width_px, .height = self.cell_height_px }
            else
                null,
        });
        self.cols = self.terminal.cols;
        self.rows = self.terminal.rows;
        self.render_hold = false;
    }

    /// Updates the cell pixel geometry. A cell-size-only change still goes
    /// through resize so ghostty recomputes its placement geometry.
    pub fn setCellSize(self: *Engine, width_px: u32, height_px: u32) !void {
        if (width_px == 0 or height_px == 0) return;
        if (self.cell_width_px == width_px and self.cell_height_px == height_px) return;
        self.cell_width_px = width_px;
        self.cell_height_px = height_px;
        try self.terminal.resize(self.allocator, .{
            .cols = self.terminal.cols,
            .rows = self.terminal.rows,
            .cell_size_px = .{ .width = width_px, .height = height_px },
        });
    }

    pub fn scrollViewport(self: *Engine, delta: isize) void {
        self.terminal.scrollViewport(.{ .delta = delta });
    }

    pub fn scrollToTop(self: *Engine) void {
        self.terminal.scrollViewport(.top);
    }

    pub fn scrollToBottom(self: *Engine) void {
        self.terminal.scrollViewport(.bottom);
    }

    pub fn isAtShellInput(self: *const Engine) bool {
        return self.terminal.screens.active.cursor.semantic_content == .input;
    }

    pub fn promptInput(self: *Engine, allocator: Allocator) !?[:0]const u8 {
        const screen = self.terminal.screens.active;
        const cursor = screen.cursor;
        if (!self.isAtShellInput()) return null;
        const at = cursor.page_pin.*;
        if (at.x == 0) return try allocator.allocSentinel(u8, 0, 0);
        const end = at.left(1);
        if (end.rowAndCell().cell.semantic_content != .input) return try allocator.allocSentinel(u8, 0, 0);
        var start = end;
        while (start.x > 0) {
            const prev = start.left(1);
            if (prev.rowAndCell().cell.semantic_content != .input) break;
            start = prev;
        }
        return try screen.selectionString(allocator, .{ .sel = .init(start, end, false), .trim = false });
    }

    pub fn title(self: *const Engine) ?[]const u8 {
        return self.terminal.getTitle();
    }

    pub fn pwd(self: *const Engine) ?[]const u8 {
        return self.terminal.getPwd();
    }

    pub fn encodeKey(self: *const Engine, writer: *Io.Writer, event: Input.KeyEvent) !void {
        try Input.encodeKey(writer, event, Input.KeyEncodeOptions.fromTerminal(&self.terminal));
    }

    pub fn encodeFocus(self: *const Engine, writer: *Io.Writer, focused: bool) !void {
        if (!self.terminal.modes.get(.focus_event)) return;
        try Input.encodeFocus(writer, if (focused) .gained else .lost);
    }

    pub fn mouseReporting(self: *const Engine) bool {
        return self.terminal.flags.mouse_event != .none;
    }

    pub fn encodeMouse(self: *const Engine, writer: *Io.Writer, event: Input.MouseEncodeEvent) !void {
        const options: Input.MouseEncodeOptions = .{
            .event = self.terminal.flags.mouse_event,
            .format = self.terminal.flags.mouse_format,
            .size = .{
                .screen = .{ .width = self.cols, .height = self.rows },
                .cell = .{ .width = 1, .height = 1 },
                .padding = .{},
            },
        };
        try Input.encodeMouse(writer, event, options);
    }

    pub fn pasteOptions(self: *const Engine) Input.PasteOptions {
        return Input.PasteOptions.fromTerminal(&self.terminal);
    }
};

fn applyColors(terminal: *Terminal, colors: Colors) void {
    terminal.colors.background = .init(rgb(colors.background));
    terminal.colors.foreground = .init(rgb(colors.foreground));
    if (colors.has_cursor) terminal.colors.cursor = .init(rgb(colors.cursor));
    for (colors.ansi, 0..) |color, index| {
        terminal.colors.palette.set(@intCast(index), rgb(color));
    }
}

fn fromHandler(handler: *TerminalStream.Handler) *Engine {
    const wrapper: *LineHandler = @fieldParentPtr("inner", handler);
    return wrapper.owner;
}

fn writePtyEffect(handler: *TerminalStream.Handler, data: []const u8) void {
    const self = fromHandler(handler);
    self.host.emit(.reply, data);
}

fn bellEffect(handler: *TerminalStream.Handler) void {
    const self = fromHandler(handler);

    self.host.emit(.bell, "");
}

fn titleEffect(handler: *TerminalStream.Handler) void {
    const self = fromHandler(handler);
    if (self.terminal.getTitle()) |title| {
        self.host.emit(.title, title);
    }
}

fn pwdEffect(handler: *TerminalStream.Handler) void {
    const self = fromHandler(handler);
    if (self.terminal.getPwd()) |pwd| {
        self.host.emit(.pwd, pwd);
    }
}

fn resetEffect(handler: *TerminalStream.Handler) void {
    const self = fromHandler(handler);
    self.host.emit(.reset, "");
}

fn renderHoldEffect(handler: *TerminalStream.Handler, held: bool) void {
    const self = fromHandler(handler);
    self.render_hold = held;
    if (held) {
        // Capture exactly the frame the program wants left on screen.
        self.render_state.update(self.allocator, &self.terminal) catch {};
    }
    self.host.emit(if (held) .render_hold else .render_release, "");
}

fn deviceAttributesEffect(_: *TerminalStream.Handler) ghostty.device_attributes.Attributes {
    return .{};
}

fn colorSchemeEffect(_: *TerminalStream.Handler) ?ghostty.device_status.ColorScheme {
    return .dark;
}

fn sizeEffect(handler: *TerminalStream.Handler) ?ghostty.size_report.Size {
    const self = fromHandler(handler);
    return .{
        .rows = self.rows,
        .columns = self.cols,
        .cell_width = 1,
        .cell_height = 1,
    };
}

fn rgb(c: abi.RGB) ghostty.color.RGB {
    return .{ .r = c.r, .g = c.g, .b = c.b };
}
fn engine(h: *abi.Handle) *Engine {
    return @ptrCast(@alignCast(h));
}
fn reader(h: *const abi.Handle) *const Engine {
    return @ptrCast(@alignCast(h));
}
fn packedColor(c: ghostty.color.RGB) u32 {
    return (1 << 24) | (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b;
}
extern fn minecode_vt_log(level: u8, msg: abi.Bytes) void;
pub const std_options: std.Options = .{ .logFn = log };
fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    const scoped_format = if (scope == .default) format else @tagName(scope) ++ ": " ++ format;
    const msg = std.fmt.bufPrint(&buffer, scoped_format, args) catch return;
    minecode_vt_log(@backingInt(level), abi.Bytes.from(msg));
}
const cell_attrs = @import("cell-attrs");

export fn minecode_vt_create(a: *const std.mem.Allocator, io: *const std.Io, options: *const abi.Options, handle: **abi.Handle) abi.Status {
    const self = a.create(Engine) catch return .out_of_memory;
    self.init(a.*, io.*, options.*) catch |err| {
        a.destroy(self);
        return .from(err);
    };
    handle.* = @ptrCast(self);
    return .ok;
}

export fn minecode_vt_destroy(h: *abi.Handle) void {
    const self = engine(h);
    const allocator = self.allocator;
    self.deinit();
    allocator.destroy(self);
}

export fn minecode_vt_feed(h: *abi.Handle, data: abi.Bytes, lines: bool, cursor_moves: bool) void {
    const self = engine(h);
    self.line_data_enabled = lines;
    self.line_data_cursor_moves = cursor_moves;
    self.feed(data.slice());
}

export fn minecode_vt_line(h: *abi.Handle, enabled: bool) void {
    const self = engine(h);
    self.line_data_enabled = enabled;
    self.emitLineData();
}

export fn minecode_vt_update(h: *abi.Handle, frame: *abi.Frame) bool {
    const self = engine(h);
    self.update() catch return false;
    const state = &self.render_state;
    const pos = state.cursor.viewport;
    frame.* = .{
        .rows = @intCast(@min(state.rows, state.row_data.len)),
        .cols = state.cols,
        .cursor_x = if (pos) |v| v.x else 0,
        .cursor_y = if (pos) |v| v.y else 0,
        .cursor_visible = state.cursor.visible and pos != null,
        .dirty = state.dirty != .false,
        .held = self.render_hold,
    };
    return true;
}

export fn minecode_vt_clean(h: *abi.Handle) void {
    engine(h).cleanRenderState();
}

export fn minecode_vt_resize(h: *abi.Handle, cols: u16, rows: u16) abi.Status {
    engine(h).resize(cols, rows) catch |err| return .from(err);
    return .ok;
}

export fn minecode_vt_scroll(h: *abi.Handle, delta: isize) void {
    engine(h).scrollViewport(delta);
}

export fn minecode_vt_top(h: *abi.Handle) void {
    engine(h).scrollToTop();
}

export fn minecode_vt_bottom(h: *abi.Handle) void {
    engine(h).scrollToBottom();
}

export fn minecode_vt_at_input(h: *const abi.Handle) bool {
    return reader(h).isAtShellInput();
}

export fn minecode_vt_prompt(h: *abi.Handle, a: *const std.mem.Allocator, out: *abi.Bytes) abi.PromptResult {
    const input = (engine(h).promptInput(a.*) catch return .out_of_memory) orelse return .no_input;
    out.* = abi.Bytes.from(input);
    return .text;
}

export fn minecode_vt_title(h: *const abi.Handle, out: *abi.Bytes) bool {
    out.* = abi.Bytes.from(reader(h).title() orelse return false);
    return true;
}

export fn minecode_vt_pwd(h: *const abi.Handle, out: *abi.Bytes) bool {
    out.* = abi.Bytes.from(reader(h).pwd() orelse return false);
    return true;
}

export fn minecode_vt_mouse_reporting(h: *const abi.Handle) bool {
    return reader(h).mouseReporting();
}

export fn minecode_vt_focus(h: *const abi.Handle, focused: bool, out: *abi.Output) bool {
    var writer = Io.Writer.fixed(out.ptr[0..out.capacity]);
    reader(h).encodeFocus(&writer, focused) catch return false;
    out.len = writer.buffered().len;
    return true;
}

export fn minecode_vt_key(h: *const abi.Handle, key: *const abi.KeyEvent, out: *abi.Output) bool {
    var writer = Io.Writer.fixed(out.ptr[0..out.capacity]);
    reader(h).encodeKey(&writer, .{
        .action = .press,
        .key = switch (key.key) {
            inline else => |k| @field(Input.Key, @tagName(k)),
        },
        .mods = .{ .shift = key.mods.shift, .alt = key.mods.alt, .ctrl = key.mods.ctrl },
        .consumed_mods = .{ .shift = key.consumed_shift },
        .utf8 = key.utf8.slice(),
        .unshifted_codepoint = @intCast(key.unshifted_codepoint),
    }) catch return false;
    out.len = writer.buffered().len;
    return true;
}

export fn minecode_vt_mouse(h: *const abi.Handle, mouse: *const abi.MouseEvent, out: *abi.Output) bool {
    var writer = Io.Writer.fixed(out.ptr[0..out.capacity]);
    reader(h).encodeMouse(&writer, .{
        .action = switch (mouse.action) {
            inline else => |k| @field(@FieldType(Input.MouseEncodeEvent, "action"), @tagName(k)),
        },
        .button = switch (mouse.button) {
            .none => null,
            inline else => |b| @field(Input.MouseButton, @tagName(b)),
        },
        .pos = .{ .x = mouse.x, .y = mouse.y },
        .mods = .{ .shift = mouse.mods.shift, .alt = mouse.mods.alt, .ctrl = mouse.mods.ctrl },
    }) catch return false;
    out.len = writer.buffered().len;
    return true;
}

export fn minecode_vt_paste(h: *const abi.Handle, data: [*]u8, len: usize, parts: *[3]abi.Bytes) void {
    const result = Input.encodePaste(data[0..len], reader(h).pasteOptions());
    for (result, parts) |s, *out| out.* = abi.Bytes.from(s);
}

export fn minecode_vt_row(h: *const abi.Handle, y: usize, start: usize, cells: [*]abi.Cell, count: usize) void {
    const state = &reader(h).render_state;
    const row = state.row_data.get(y);
    const raw_cells = row.cells.items(.raw);
    const styles = row.cells.items(.style);
    const graphemes = row.cells.items(.grapheme);
    var previous_style: ?@FieldType(ghostty.page.Cell, "style_id") = null;
    var paint: Paint = undefined;
    for (cells[0..count], start..) |*out, x| {
        const raw = raw_cells[x];
        if (raw.wide == .spacer_tail or raw.wide == .spacer_head) {
            out.* = .{ .spacer = true };
            continue;
        }
        // Style IDs are page-local; a render row is always within one page.
        // Color-only cells carry their own background in the raw cell.
        const style_id = switch (raw.content_tag) {
            .codepoint, .codepoint_grapheme => raw.style_id,
            .bg_color_palette, .bg_color_rgb => null,
        };
        if (style_id == null or previous_style != style_id) {
            paint = resolveStyle(state, raw, if (raw.hasStyling()) styles[x] else .{});
            previous_style = style_id;
        }
        const cluster = if (raw.hasGrapheme()) graphemes[x] else &.{};
        out.* = .{
            .fg = paint.fg,
            .bg = paint.bg,
            .attrs = paint.attrs,
            .width = raw.gridWidth(),
            .codepoint = if (raw.hasText()) raw.codepoint() else 0,
            .grapheme = if (cluster.len > 0) @ptrCast(cluster.ptr) else null,
            .grapheme_len = cluster.len,
        };
    }
}

const Paint = struct { fg: u32, bg: u32, attrs: u16 };
fn resolveStyle(state: *const RenderState, raw: ghostty.page.Cell, style: Style) Paint {
    var fg = style.fg(.{
        .default = state.colors.foreground,
        .palette = &state.colors.palette,
        .bold = .bright,
    });
    var bg = style.bg(&raw, &state.colors.palette) orelse state.colors.background;
    if (style.flags.inverse) {
        const tmp = fg;
        fg = bg;
        bg = tmp;
    }
    if (style.flags.invisible) fg = bg;

    var attrs: u16 = 0;
    if (style.flags.bold) attrs |= cell_attrs.Attr.bold;
    if (style.flags.faint) attrs |= cell_attrs.Attr.dim;
    if (style.flags.italic) attrs |= cell_attrs.Attr.italic;
    if (style.flags.underline != .none) attrs |= cell_attrs.Attr.underline;
    if (style.flags.strikethrough) attrs |= cell_attrs.Attr.strikethrough;
    if (style.flags.blink) attrs |= cell_attrs.Attr.blink;
    if (style.flags.overline) attrs |= cell_attrs.Attr.overline;

    return .{ .fg = packedColor(fg), .bg = packedColor(bg), .attrs = attrs };
}

export fn minecode_vt_grapheme(base: u32, cluster: *const abi.Grapheme, count: usize, out: *abi.Output) void {
    const codepoints: [*]const u21 = @ptrCast(@alignCast(cluster));
    const buffer = out.ptr[0..out.capacity];
    // Ghostty keeps the base scalar in the cell and only the trailing
    // scalars in its grapheme allocation.
    var writer = Io.Writer.fixed(buffer);
    writer.print("{u}", .{@as(u21, @intCast(base))}) catch {
        out.len = 0;
        return;
    };
    var len: usize = writer.end;
    for (codepoints[0..count]) |codepoint| {
        var encoded: [4]u8 = undefined;
        const size = std.unicode.utf8Encode(codepoint, &encoded) catch continue;
        if (len + size > buffer.len) break;
        @memcpy(buffer[len .. len + size], encoded[0..size]);
        len += size;
    }
    out.len = len;
}

fn decodePng(allocator: Allocator, data: []const u8) ghostty.sys.DecodeError!ghostty.sys.Image {
    const decoded = wuffs.png.decode(allocator, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WuffsError, error.Overflow => return error.InvalidData,
    };
    return .{ .width = decoded.width, .height = decoded.height, .data = decoded.data };
}

fn abiImageLayer(layer: RenderState.ImageLayer) abi.ImageLayer {
    return switch (layer) {
        inline else => |kind| @field(abi.ImageLayer, @tagName(kind)),
    };
}

fn abiPlacementKind(kind: RenderState.KittyPlacement.Kind) abi.PlacementKind {
    return switch (kind) {
        inline else => |value| @field(abi.PlacementKind, @tagName(value)),
    };
}

export fn minecode_vt_cell_size(h: *abi.Handle, width_px: u32, height_px: u32) abi.Status {
    engine(h).setCellSize(width_px, height_px) catch |err| return .from(err);
    return .ok;
}

export fn minecode_vt_placements(h: *const abi.Handle, out: ?[*]abi.Placement, capacity: usize) usize {
    const placed = reader(h).render_state.kitty.placed.items;
    if (out) |buffer| {
        const count = @min(capacity, placed.len);
        for (placed[0..count], buffer[0..count]) |placement, *slot| {
            const kitty = placement.protocol.kitty;
            slot.* = .{
                .kind = abiPlacementKind(kitty.kind),
                .image_id = placement.image_id,
                .placement_id = kitty.placement_id,
                .image_generation = placement.image_generation,
                .layer = abiImageLayer(placement.layer),
                .z = placement.z,
                .x = placement.x,
                .y = placement.y,
                .cols = placement.cols,
                .rows = placement.rows,
                .offset_x = placement.offset_x,
                .offset_y = placement.offset_y,
                .width = placement.width,
                .height = placement.height,
                .source_x = placement.source_x,
                .source_y = placement.source_y,
                .source_width = placement.source_width,
                .source_height = placement.source_height,
            };
        }
    }
    return placed.len;
}

/// The cell grid a virtual placement addresses. Ghostty resolves unspecified
/// columns or rows from the image dimensions and the cell pixel size.
fn placeholderGrid(self: *const Engine, image_id: u32, placement_id: u32) struct { cols: u32, rows: u32 } {
    const storage = &self.terminal.screens.active.kitty_images;
    const target = storage.placeholderTarget(image_id, placement_id) orelse return .{ .cols = 0, .rows = 0 };
    var cols = target.placement.columns;
    var rows = target.placement.rows;
    if (cols == 0 or rows == 0) {
        const image = storage.imageById(image_id) orelse return .{ .cols = 0, .rows = 0 };
        const cell_width = self.terminal.width_px / @max(self.terminal.cols, 1);
        const cell_height = self.terminal.height_px / @max(self.terminal.rows, 1);
        if (cell_width == 0 or cell_height == 0) return .{ .cols = 0, .rows = 0 };
        if (cols == 0) cols = (image.width + cell_width - 1) / cell_width;
        if (rows == 0) rows = (image.height + cell_height - 1) / cell_height;
    }
    return .{ .cols = cols, .rows = rows };
}

export fn minecode_vt_placeholders(h: *const abi.Handle, out: ?[*]abi.Placeholder, capacity: usize) usize {
    const self = reader(h);
    const state = &self.render_state;
    const placeholders = state.row_data.items(.placeholders);
    const range = state.rowDataRange();
    var total: usize = 0;
    for (range.start..range.end) |row_index| {
        for (placeholders[row_index].items) |run| {
            if (run.state != .visible) continue;
            if (out) |buffer| if (total < capacity) {
                const grid = placeholderGrid(self, run.image_id, run.placement_id);
                buffer[total] = .{
                    .x = run.x,
                    .y = @intCast(state.viewportY(row_index)),
                    .width = run.width,
                    .image_id = run.image_id,
                    .placement_id = run.placement_id,
                    .row = run.row,
                    .col = run.col,
                    .image_generation = run.geometry.image_generation,
                    .grid_cols = grid.cols,
                    .grid_rows = grid.rows,
                };
            };
            total += 1;
        }
    }
    return total;
}

export fn minecode_vt_image_rgba(h: *const abi.Handle, image_id: u32, a: *const std.mem.Allocator, out: *abi.ImagePixels) abi.Status {
    const storage = &reader(h).terminal.screens.active.kitty_images;
    const image = storage.imageById(image_id) orelse return .invalid_value;
    const data = image.renderData().bytes() orelse return .invalid_value;
    if (image.width == 0 or image.height == 0 or image.format == .png) return .invalid_value;
    const rgba = ghostty.kitty.graphics.pixel.rgbaFromFormat(a.*, image.format, data) catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
    };
    out.* = .{
        .ptr = rgba.ptr,
        .len = rgba.len,
        .width = image.width,
        .height = image.height,
    };
    return .ok;
}

export fn minecode_vt_mouse_shape(h: *const abi.Handle) abi.MouseShape {
    return switch (reader(h).terminal.mouse_shape) {
        inline else => |shape| @field(abi.MouseShape, @tagName(shape)),
    };
}
