// TUI-to-VT input encoding for the integrated terminal.
//
// The browser terminal feeds xterm.js DOM keyboard/mouse events. In the TUI the
// decoded `ui` events are mapped to libghostty-vt's key/mouse/paste encoders so
// the bytes follow the current terminal modes (application cursor keys, kitty
// keyboard protocol, mouse format, bracketed paste).
//
// ui.input supplies a complete bracketed paste as one text event. Only
// the focused terminal encodes that run using the child PTY's current mode.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const abi = @import("terminal-vt");
const emulator_mod = @import("./terminalEmulator.zig");

pub const TerminalEmulator = emulator_mod.TerminalEmulator;

pub const Encoder = struct {
    button_down: ?abi.MouseButton = null,

    pub fn key(self: *Encoder, allocator: Allocator, emulator: *const TerminalEmulator, event: ui.KeyEvent, out: *std.ArrayList(u8)) !void {
        if (event.from_paste and event.key == .text) return self.paste(emulator, allocator, event.key.text, out);
        if (event.key == .paste_start or event.key == .paste_end) return;
        var buffer: [512]u8 = undefined;
        var encoded = abi.Output.init(&buffer);

        var utf8: [4]u8 = undefined;
        var key_event = toKeyEvent(event);
        switch (event.key) {
            .text => |text| {
                key_event.utf8 = abi.Bytes.from(text);
            },
            .char => |codepoint| {
                const len = std.unicode.utf8Encode(codepoint, &utf8) catch 0;
                if (len > 0) {
                    key_event.utf8 = abi.Bytes.from(utf8[0..len]);
                    if (event.mods.shift and codepoint >= 'A' and codepoint <= 'Z') {
                        key_event.consumed_shift = true;
                    }
                }
                key_event.unshifted_codepoint = unshifted(codepoint, event.mods);
            },
            else => {},
        }
        if (!abi.minecode_vt_key(emulator.handle, &key_event, &encoded)) return error.WriteFailed;
        try out.appendSlice(allocator, encoded.slice());
    }

    pub fn mouse(self: *Encoder, allocator: Allocator, emulator: *const TerminalEmulator, event: ui.MouseEvent, cols: u16, rows: u16, out: *std.ArrayList(u8)) !bool {
        _ = cols;
        _ = rows;
        if (!emulator.mouseReporting()) return false;
        var mouse_event = abi.MouseEvent{
            .x = @as(f32, @floatFromInt(event.x)) + 0.5,
            .y = @as(f32, @floatFromInt(event.y)) + 0.5,
            .mods = .{
                .shift = event.mods.shift,
                .ctrl = event.mods.ctrl,
                .alt = event.mods.alt,
            },
        };
        switch (event.kind) {
            .down => {
                mouse_event.action = .press;
                mouse_event.button = button(event.button);
                self.button_down = if (mouse_event.button == .none) null else mouse_event.button;
            },
            .up => {
                mouse_event.action = .release;
                mouse_event.button = button(event.button);
                self.button_down = null;
            },
            .move => {
                mouse_event.action = .motion;
                mouse_event.button = self.button_down orelse .none;
            },
            .wheel => {
                mouse_event.action = .press;
                if (event.delta_y < 0) {
                    mouse_event.button = .four;
                } else if (event.delta_y > 0) {
                    mouse_event.button = .five;
                } else if (event.delta_x < 0) {
                    mouse_event.button = .six;
                } else if (event.delta_x > 0) {
                    mouse_event.button = .seven;
                } else {
                    return false;
                }
            },
            .cancel => {
                self.button_down = null;
                return false;
            },
            .click, .dblclick => return false,
        }
        var buffer: [128]u8 = undefined;
        var encoded = abi.Output.init(&buffer);
        if (!abi.minecode_vt_mouse(emulator.handle, &mouse_event, &encoded)) return error.WriteFailed;
        try out.appendSlice(allocator, encoded.slice());
        return encoded.len != 0;
    }

    pub fn focus(self: *Encoder, allocator: Allocator, emulator: *const TerminalEmulator, focused: bool, out: *std.ArrayList(u8)) !void {
        _ = self;
        var buffer: [32]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try emulator.encodeFocus(&writer, focused);
        try out.appendSlice(allocator, writer.buffered());
    }

    pub fn paste(
        self: *Encoder,
        emulator: *const TerminalEmulator,
        allocator: Allocator,
        content: []const u8,
        out: *std.ArrayList(u8),
    ) !void {
        _ = self;
        if (content.len == 0) return;
        const data = try allocator.dupe(u8, content);
        defer allocator.free(data);
        var parts: [3]abi.Bytes = undefined;
        abi.minecode_vt_paste(emulator.handle, data.ptr, data.len, &parts);
        for (parts) |part| try out.appendSlice(allocator, part.slice());
    }
};

fn toKeyEvent(event: ui.KeyEvent) abi.KeyEvent {
    return .{
        .key = keyFor(event.key),
        .mods = .{
            .shift = event.mods.shift or event.key == .backtab,
            .ctrl = event.mods.ctrl,
            .alt = event.mods.alt,
        },
    };
}

fn keyFor(key: ui.Key) abi.Key {
    return switch (key) {
        .text, .char, .paste_start, .paste_end => .unidentified,
        .enter => .enter,
        .backspace => .backspace,
        .delete => .delete,
        .insert => .insert,
        .tab, .backtab => .tab,
        .escape => .escape,
        .left => .arrow_left,
        .right => .arrow_right,
        .up => .arrow_up,
        .down => .arrow_down,
        .home => .home,
        .end => .end,
        .page_up => .page_up,
        .page_down => .page_down,
        .f1 => .f1,
        .f2 => .f2,
        .f3 => .f3,
        .f4 => .f4,
        .f5 => .f5,
        .f6 => .f6,
        .f7 => .f7,
        .f8 => .f8,
        .f9 => .f9,
        .f10 => .f10,
        .f11 => .f11,
        .f12 => .f12,
    };
}

fn button(button_kind: ui.MouseButton) abi.MouseButton {
    return switch (button_kind) {
        .none => .none,
        .left => .left,
        .middle => .middle,
        .right => .right,
    };
}

fn unshifted(codepoint: u21, mods: ui.Modifiers) u21 {
    if (mods.shift and codepoint >= 'A' and codepoint <= 'Z') return codepoint + ('a' - 'A');
    return codepoint;
}

test "terminalInput: mixed keys and bracketed paste reach the encoder in wire order" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var emulator: TerminalEmulator = undefined;
    try emulator.init(allocator, std.testing.io, .{ .cols = 80, .rows = 24, .host = .{ .context = undefined } });
    defer emulator.deinit();
    emulator.feed("\x1b[?2004h");
    const input = "a\x1b[200~one\ntwo\x1b[201~b";
    var keys = try ui.input.decodeKeys(allocator, input);
    defer keys.deinit(allocator);
    var encoder = Encoder{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (keys.items) |key_event| try encoder.key(allocator, &emulator, key_event, &out);
    try std.testing.expectEqualStrings(input, out.items);
}

test "terminalInput: an incomplete paste leaves only its prefix available" {
    const allocator = std.testing.allocator;
    var result = try ui.input.decodeWithRemainder(allocator, "a\x1b[200~unfinished");
    defer result.items.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), result.consumed);
    try std.testing.expectEqual(@as(usize, 1), result.items.items.len);
    const first = result.items.items[0].key;
    try std.testing.expect(!first.from_paste);
    try std.testing.expectEqualStrings("a", first.key.text);
}

test "terminalInput: named keys encode through ghostty" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var emulator: TerminalEmulator = undefined;
    try emulator.init(allocator, io, .{
        .cols = 80,
        .rows = 24,
        .host = .{ .context = undefined },
    });
    defer emulator.deinit();
    var encoder = Encoder{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try encoder.key(allocator, &emulator, .{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } }, &out);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, 0x03) != null);

    out.clearRetainingCapacity();
    try encoder.key(allocator, &emulator, .{ .key = .up }, &out);
    try std.testing.expectEqualStrings("\x1b[A", out.items);

    out.clearRetainingCapacity();
    try encoder.key(allocator, &emulator, .{ .key = .{ .text = "abc" } }, &out);
    try std.testing.expectEqualStrings("abc", out.items);
}
