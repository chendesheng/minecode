//! Private ABI of the separately compiled, pinned Ghostty adapter. Both sides
//! use the same Zig toolchain for the injected allocator and I/O vtables.
//! Frame data remains owned by the archive until the next render state update.
const std = @import("std");
pub const Handle = opaque {};
pub const RGB = extern struct { r: u8, g: u8, b: u8 };
pub const Bytes = extern struct {
    ptr: [*]const u8,
    len: usize,
    pub fn from(s: []const u8) Bytes {
        return .{ .ptr = s.ptr, .len = s.len };
    }
    pub fn slice(self: Bytes) []const u8 {
        return self.ptr[0..self.len];
    }
};
pub const Frame = extern struct {
    rows: u16,
    cols: u16,
    cursor_x: u16,
    cursor_y: u16,
    cursor_visible: bool,
    dirty: bool,
    held: bool,
};
pub const Grapheme = opaque {};
pub const Cell = extern struct {
    fg: u32 = 0,
    bg: u32 = 0,
    attrs: u16 = 0,
    width: u8 = 0,
    spacer: bool = false,
    codepoint: u32 = 0,
    grapheme: ?*const Grapheme = null,
    grapheme_len: usize = 0,
};
pub const MouseButton = enum(u8) { none, left, middle, right, four, five, six, seven };
pub const Action = enum(u8) { press, release, motion };
pub const Mods = extern struct { shift: bool = false, ctrl: bool = false, alt: bool = false };
pub const Key = enum(u8) { unidentified, enter, backspace, delete, insert, tab, escape, arrow_left, arrow_right, arrow_up, arrow_down, home, end, page_up, page_down, f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12 };
pub const KeyEvent = extern struct {
    key: Key,
    mods: Mods,
    consumed_shift: bool = false,
    utf8: Bytes = Bytes.from(""),
    unshifted_codepoint: u32 = 0,
};
pub const MouseEvent = extern struct {
    x: f32,
    y: f32,
    mods: Mods,
    action: Action = .press,
    button: MouseButton = .none,
};
/// The application owns the host. Events borrow their bytes until the callback returns.
pub const Event = enum(u8) { reply, bell, title, pwd, reset, render_hold, render_release, line };
pub const Host = extern struct {
    context: *const anyopaque,
    callback: *const fn (*const anyopaque, Event, Bytes) callconv(.c) void,

    pub fn emit(self: Host, event: Event, data: []const u8) void {
        self.callback(self.context, event, Bytes.from(data));
    }
};
pub const Colors = extern struct {
    foreground: RGB,
    background: RGB,
    cursor: RGB,
    has_cursor: bool,
    ansi: [16]RGB,
};
pub const Options = extern struct {
    cols: u16,
    rows: u16,
    scrollback_lines: usize,
    has_scrollback_limit: bool,
    colors: Colors,
    host: Host,
};
pub const Status = enum(u8) {
    ok,
    out_of_memory,
    invalid_value,
    pub fn check(self: Status) !void {
        return switch (self) {
            .ok => {},
            .out_of_memory => error.OutOfMemory,
            .invalid_value => error.InvalidValue,
        };
    }
    pub fn from(err: error{ OutOfMemory, InvalidValue }) Status {
        return switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.InvalidValue => .invalid_value,
        };
    }
};
pub const Output = extern struct {
    ptr: [*]u8,
    capacity: usize,
    len: usize = 0,
    pub fn init(buf: []u8) Output {
        return .{ .ptr = buf.ptr, .capacity = buf.len };
    }
    pub fn slice(self: Output) []const u8 {
        return self.ptr[0..self.len];
    }
};
pub extern fn minecode_vt_create(a: *const std.mem.Allocator, io: *const std.Io, options: *const Options, handle: **Handle) Status;
pub extern fn minecode_vt_destroy(h: *Handle) void;
pub extern fn minecode_vt_feed(h: *Handle, data: Bytes, lines: bool, cursor_moves: bool) void;
pub extern fn minecode_vt_line(h: *Handle, enabled: bool) void;
pub extern fn minecode_vt_update(h: *Handle, frame: *Frame) bool;
pub extern fn minecode_vt_clean(h: *Handle) void;
pub extern fn minecode_vt_resize(h: *Handle, cols: u16, rows: u16) Status;
pub extern fn minecode_vt_scroll(h: *Handle, delta: isize) void;
pub extern fn minecode_vt_top(h: *Handle) void;
pub extern fn minecode_vt_bottom(h: *Handle) void;
pub extern fn minecode_vt_at_input(h: *const Handle) bool;
pub const PromptResult = enum(u8) { no_input, text, out_of_memory };
pub extern fn minecode_vt_prompt(h: *Handle, a: *const std.mem.Allocator, out: *Bytes) PromptResult;
pub extern fn minecode_vt_title(h: *const Handle, out: *Bytes) bool;
pub extern fn minecode_vt_pwd(h: *const Handle, out: *Bytes) bool;
pub extern fn minecode_vt_mouse_reporting(h: *const Handle) bool;
pub extern fn minecode_vt_focus(h: *const Handle, focused: bool, out: *Output) bool;
pub extern fn minecode_vt_key(h: *const Handle, key: *const KeyEvent, out: *Output) bool;
pub extern fn minecode_vt_mouse(h: *const Handle, mouse: *const MouseEvent, out: *Output) bool;
pub extern fn minecode_vt_paste(h: *const Handle, data: [*]u8, len: usize, parts: *[3]Bytes) void;
pub extern fn minecode_vt_row(h: *const Handle, y: usize, start: usize, cells: [*]Cell, count: usize) void;
pub extern fn minecode_vt_grapheme(base: u32, cluster: *const Grapheme, count: usize, out: *Output) void;

/// The layer an image is drawn in, relative to the terminal text. These
/// match `RenderState.ImageLayer` from the Ghostty render state.
pub const ImageLayer = enum(u8) { below_background, below_text, above_text };
pub const PlacementKind = enum(u8) { virtual, relative, fixed };

/// A Kitty graphics placement that has no placeholder cells of its own: a
/// placement fixed to a screen cell, or one positioned relative to another
/// placement. `x`/`y` are viewport cells and may be negative for a placement
/// that is partly above the captured rows; `cols`/`rows` is the covered cell
/// rectangle. The remaining fields are the placement geometry in image and
/// pixel coordinates, as described by `RenderState.ImagePlacement`.
pub const Placement = extern struct {
    kind: PlacementKind = .fixed,
    image_id: u32 = 0,
    placement_id: u32 = 0,
    image_generation: u64 = 0,
    layer: ImageLayer = .above_text,
    z: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    cols: u32 = 0,
    rows: u32 = 0,
    offset_x: u32 = 0,
    offset_y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    source_x: u32 = 0,
    source_y: u32 = 0,
    source_width: u32 = 0,
    source_height: u32 = 0,
};

/// A run of adjacent Unicode placeholder cells in one viewport row. `x` and
/// `width` are cells in the run, `row` and `col` index the image's cell grid
/// (the diacritics the placeholder cells carry), and `grid_cols`/`grid_rows`
/// is the virtual placement's full cell grid. The renderer uses the grid to
/// declare the virtual placement for the image it transmits to the outer
/// terminal.
pub const Placeholder = extern struct {
    x: u32 = 0,
    y: i32 = 0,
    width: u32 = 0,
    image_id: u32 = 0,
    placement_id: u32 = 0,
    row: u32 = 0,
    col: u32 = 0,
    image_generation: u64 = 0,
    grid_cols: u32 = 0,
    grid_rows: u32 = 0,
};

/// Decoded RGBA pixels returned for one image ID. The caller owns `ptr` and
/// frees it with the allocator it passed to `minecode_vt_image_rgba`.
pub const ImagePixels = extern struct {
    ptr: [*]u8,
    len: usize,
    width: u32,
    height: u32,
};

/// Sets the pixel geometry of one terminal cell. Kitty graphics placement
/// geometry is defined in pixels; without this every placement is hidden.
pub extern fn minecode_vt_cell_size(h: *Handle, width_px: u32, height_px: u32) Status;
/// Fills `out` with up to `capacity` non-placeholder placements and returns
/// their total count. A null `out` only returns the count.
pub extern fn minecode_vt_placements(h: *const Handle, out: ?[*]Placement, capacity: usize) usize;
/// Fills `out` with up to `capacity` visible placeholder runs and returns
/// their total count. A null `out` only returns the count.
pub extern fn minecode_vt_placeholders(h: *const Handle, out: ?[*]Placeholder, capacity: usize) usize;
/// Returns a newly allocated RGBA copy of the image currently displayed for
/// `image_id`. The copy is owned by `a` and is passed back to the caller.
pub extern fn minecode_vt_image_rgba(h: *const Handle, image_id: u32, a: *const std.mem.Allocator, out: *ImagePixels) Status;

/// The pointer shape an application requested with OSC 22. These names match
/// W3C's cursor keywords (with the protocol's hyphenated names written as
/// underscores), as parsed by Ghostty's mouse shape enum.
pub const MouseShape = enum(u8) {
    default,
    context_menu,
    help,
    pointer,
    progress,
    wait,
    cell,
    crosshair,
    text,
    vertical_text,
    alias,
    copy,
    move,
    no_drop,
    not_allowed,
    grab,
    grabbing,
    all_scroll,
    col_resize,
    row_resize,
    n_resize,
    e_resize,
    s_resize,
    w_resize,
    ne_resize,
    nw_resize,
    se_resize,
    sw_resize,
    ew_resize,
    ns_resize,
    nesw_resize,
    nwse_resize,
    zoom_in,
    zoom_out,
};
/// Returns the current OSC 22 pointer shape for the active screen.
pub extern fn minecode_vt_mouse_shape(h: *const Handle) MouseShape;
