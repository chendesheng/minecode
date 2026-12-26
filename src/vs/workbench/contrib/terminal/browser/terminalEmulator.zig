// Terminal counterpart of xtermTerminal.ts. The private engine archive owns
// the parser and VT state. Rows are borrowed until the next engine update.
const std = @import("std");
const abi = @import("terminal-vt");
const terminal_images = @import("./terminalImages.zig");
const Allocator = std.mem.Allocator;
const RGB = abi.RGB;
/// RGB terminal colors. The default 256-color palette is ghostty's; the first
/// sixteen entries are overridden with the active workbench theme.
pub const Colors = struct {
    foreground: RGB = .{ .r = 0xCC, .g = 0xCC, .b = 0xCC },
    background: RGB = .{ .r = 0x1E, .g = 0x1E, .b = 0x1E },
    cursor: ?RGB = null,
    ansi: [16]RGB = default_ansi,

    pub const default_ansi = [16]RGB{
        .{ .r = 0x00, .g = 0x00, .b = 0x00 },
        .{ .r = 0xCD, .g = 0x31, .b = 0x31 },
        .{ .r = 0x0D, .g = 0xBC, .b = 0x79 },
        .{ .r = 0xE5, .g = 0xE5, .b = 0x10 },
        .{ .r = 0x24, .g = 0x72, .b = 0xC8 },
        .{ .r = 0xBC, .g = 0x3F, .b = 0xBC },
        .{ .r = 0x11, .g = 0xA8, .b = 0xCD },
        .{ .r = 0xE5, .g = 0xE5, .b = 0xE5 },
        .{ .r = 0x66, .g = 0x66, .b = 0x66 },
        .{ .r = 0xF1, .g = 0x4C, .b = 0x4C },
        .{ .r = 0x23, .g = 0xD1, .b = 0x8B },
        .{ .r = 0xF5, .g = 0xF5, .b = 0x43 },
        .{ .r = 0x3B, .g = 0x8E, .b = 0xEA },
        .{ .r = 0xD6, .g = 0x7C, .b = 0xD6 },
        .{ .r = 0x29, .g = 0xB8, .b = 0xDB },
        .{ .r = 0xE5, .g = 0xE5, .b = 0xE5 },
    };
};

/// Callbacks the engine uses to talk back to the instance/process. All are
/// invoked synchronously from `feed`; they must only queue work, not block.
pub const Host = struct {
    context: *anyopaque,
    write_pty: *const fn (*anyopaque, []const u8) void = noWrite,
    bell: *const fn (*anyopaque) void = noBell,
    title_changed: *const fn (*anyopaque, []const u8) void = noTitle,
    pwd_changed: *const fn (*anyopaque, []const u8) void = noPwd,
    reset: *const fn (*anyopaque) void = noReset,
    render_hold: *const fn (*anyopaque, bool) void = noHold,
    line_data: ?*const fn (*anyopaque, []const u8) void = null,

    fn deliver(ctx: *const anyopaque, event: abi.Event, bytes: abi.Bytes) callconv(.c) void {
        const self: *const Host = @ptrCast(@alignCast(ctx));
        switch (event) {
            .reply => self.write_pty(self.context, bytes.slice()),
            .bell => self.bell(self.context),
            .title => self.title_changed(self.context, bytes.slice()),
            .pwd => self.pwd_changed(self.context, bytes.slice()),
            .reset => self.reset(self.context),
            .render_hold, .render_release => self.render_hold(self.context, event == .render_hold),
            .line => if (self.line_data) |listener| listener(self.context, bytes.slice()),
        }
    }

    fn noWrite(_: *anyopaque, _: []const u8) void {}
    fn noBell(_: *anyopaque) void {}
    fn noTitle(_: *anyopaque, _: []const u8) void {}
    fn noPwd(_: *anyopaque, _: []const u8) void {}
    fn noReset(_: *anyopaque) void {}
    fn noHold(_: *anyopaque, _: bool) void {}
};

pub const Options = struct {
    cols: u16,
    rows: u16,
    scrollback_lines: ?usize = 1000,
    colors: Colors = .{},
    host: Host,
};

pub const Cell = abi.Cell;
pub const TerminalEmulator = struct {
    handle: *abi.Handle,
    host: Host,
    frame: abi.Frame = std.mem.zeroes(abi.Frame),
    line_data_enabled: bool = false,
    line_data_cursor_moves: bool = @import("builtin").os.tag == .windows,
    /// Kitty graphics uploads and virtual placements owned by the view. The
    /// renderer begins and finishes one pass per frame.
    images: terminal_images.State = .{},
    /// `terminal.integrated.enableImages`: null follows the window image
    /// runtime (which is enabled only when the host terminal supports it).
    enable_images: ?bool = null,
    /// The stream delivers synchronous effects through the host stored at this address.
    /// Keep the emulator in place until deinit.
    pub fn init(self: *TerminalEmulator, allocator: Allocator, io: std.Io, options: Options) !void {
        self.* = .{ .handle = undefined, .host = options.host };
        const colors = options.colors;
        const init_options: abi.Options = .{
            .cols = options.cols,
            .rows = options.rows,
            .scrollback_lines = options.scrollback_lines orelse 0,
            .has_scrollback_limit = options.scrollback_lines != null,
            .colors = .{ .foreground = colors.foreground, .background = colors.background, .ansi = colors.ansi, .cursor = colors.cursor orelse .{ .r = 0, .g = 0, .b = 0 }, .has_cursor = colors.cursor != null },
            .host = .{ .context = &self.host, .callback = Host.deliver },
        };
        try abi.minecode_vt_create(&allocator, &io, &init_options, &self.handle).check();
    }
    pub fn deinit(self: *TerminalEmulator) void {
        self.images.deinit();
        abi.minecode_vt_destroy(self.handle);
    }
    /// The view supplies the measured cell size; kitty graphics placement
    /// geometry is only defined in pixels once it is known.
    pub fn setCellSize(self: *TerminalEmulator, width_px: u32, height_px: u32) !void {
        if (width_px == 0 or height_px == 0) return;
        try abi.minecode_vt_cell_size(self.handle, width_px, height_px).check();
    }
    pub fn feed(self: *TerminalEmulator, bytes: []const u8) void {
        abi.minecode_vt_feed(self.handle, abi.Bytes.from(bytes), self.line_data_enabled and self.host.line_data != null, self.line_data_cursor_moves);
    }
    pub fn emitLineData(self: *TerminalEmulator) void {
        abi.minecode_vt_line(self.handle, self.line_data_enabled and self.host.line_data != null);
    }
    pub fn update(self: *TerminalEmulator) !void {
        if (!abi.minecode_vt_update(self.handle, &self.frame)) return error.OutOfMemory;
    }
    pub fn readRow(self: *const TerminalEmulator, row: usize, start: usize, out: []Cell) void {
        abi.minecode_vt_row(self.handle, row, start, out.ptr, out.len);
    }
    pub fn cleanRenderState(self: *TerminalEmulator) void {
        abi.minecode_vt_clean(self.handle);
    }
    pub fn resize(self: *TerminalEmulator, cols: u16, rows: u16) !void {
        try abi.minecode_vt_resize(self.handle, cols, rows).check();
        try self.update();
    }
    pub fn scrollViewport(self: *TerminalEmulator, delta: isize) void {
        abi.minecode_vt_scroll(self.handle, delta);
    }
    pub fn scrollToTop(self: *TerminalEmulator) void {
        abi.minecode_vt_top(self.handle);
    }
    pub fn scrollToBottom(self: *TerminalEmulator) void {
        abi.minecode_vt_bottom(self.handle);
    }
    pub fn isAtShellInput(self: *const TerminalEmulator) bool {
        return abi.minecode_vt_at_input(self.handle);
    }
    /// Returns the current shell input, owned by the caller.
    pub fn promptInput(self: *TerminalEmulator, allocator: Allocator) !?[:0]const u8 {
        var s: abi.Bytes = undefined;
        return switch (abi.minecode_vt_prompt(self.handle, &allocator, &s)) {
            .no_input => null,
            .text => s.ptr[0..s.len :0],
            .out_of_memory => error.OutOfMemory,
        };
    }
    pub fn title(self: *const TerminalEmulator) ?[]const u8 {
        var s: abi.Bytes = undefined;
        return if (abi.minecode_vt_title(self.handle, &s)) s.slice() else null;
    }
    pub fn pwd(self: *const TerminalEmulator) ?[]const u8 {
        var s: abi.Bytes = undefined;
        return if (abi.minecode_vt_pwd(self.handle, &s)) s.slice() else null;
    }
    pub fn mouseReporting(self: *const TerminalEmulator) bool {
        return abi.minecode_vt_mouse_reporting(self.handle);
    }
    /// The pointer shape the running application selected with OSC 22.
    pub fn mouseShape(self: *const TerminalEmulator) abi.MouseShape {
        return abi.minecode_vt_mouse_shape(self.handle);
    }
    pub fn encodeFocus(self: *const TerminalEmulator, writer: *std.Io.Writer, focused: bool) !void {
        var buffer: [32]u8 = undefined;
        var out = abi.Output.init(&buffer);
        if (!abi.minecode_vt_focus(self.handle, focused, &out)) return error.WriteFailed;
        try writer.writeAll(out.slice());
    }
};
export fn minecode_vt_log(level: u8, msg: abi.Bytes) void {
    switch (@as(std.log.Level, @fromBackingInt(@intCast(level)))) {
        inline else => |l| @field(std.log.scoped(.default), @tagName(l))("{s}", .{msg.slice()}),
    }
}
const TestSink = struct {
    written: std.ArrayList(u8),
};

fn testWrite(context: *anyopaque, data: []const u8) void {
    const self: *TestSink = @ptrCast(@alignCast(context));
    self.written.appendSlice(std.testing.allocator, data) catch {};
}

test "terminalEmulator: feeds text and updates the render state" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var state = TestSink{ .written = .empty };
    defer state.written.deinit(std.testing.allocator);

    var emulator: TerminalEmulator = undefined;
    try emulator.init(allocator, io, .{
        .cols = 20,
        .rows = 3,
        .host = .{ .context = &state, .write_pty = testWrite },
    });
    defer emulator.deinit();

    emulator.feed("hello\r\nworld");
    try emulator.update();
    try std.testing.expectEqual(@as(usize, 3), @as(usize, emulator.frame.rows));
    try std.testing.expect(emulator.frame.dirty);

    emulator.feed("\x1b]0;my-title\x07");
    try std.testing.expectEqualStrings("my-title", emulator.title().?);

    state.written.clearRetainingCapacity();
    emulator.feed("\x1b[c");
    try std.testing.expect(state.written.items.len > 0);
}

test "terminalEmulator: prompt input returns owned empty and populated strings" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var emulator: TerminalEmulator = undefined;
    try emulator.init(allocator, std.testing.io, .{
        .cols = 16,
        .rows = 2,
        .host = .{ .context = undefined },
    });
    defer emulator.deinit();
    try std.testing.expect(try emulator.promptInput(allocator) == null);
    emulator.feed("\x1b]133;A\x07$ \x1b]133;B\x07");
    const empty = (try emulator.promptInput(allocator)).?;
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
    emulator.feed("echo hi");
    const input = (try emulator.promptInput(allocator)).?;
    defer allocator.free(input);
    try std.testing.expectEqualStrings("echo hi", input);
}
