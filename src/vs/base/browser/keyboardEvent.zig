// Port of `src/vs/base/browser/keyboardEvent.ts`.
//
// The terminal has no DOM `KeyboardEvent`; `ui.event.KeyboardEvent` is the
// browser-shaped source event built from a TermDOM-style `WireKey`. The
// field/decision behavior is upstream's: legacy `charCode`/`keyCode`
// extraction, IME normalization to `KEY_IN_COMPOSITION`, the modifier chord,
// and `equals`/`toKeyCodeChord`.
//
// Terminal adaptation: `CtrlCmd` is the command modifier on every host because
// a terminal only sends Ctrl, never Cmd. The Firefox/WebKit keyCode quirks are
// unreachable from synthetic terminal events and are omitted.
const std = @import("std");
const ui = @import("ui");
const platform = @import("../common/platform.zig");
const key_codes = @import("../common/keyCodes.zig");
const key_bindings = @import("../common/keybindings.zig");

pub const KeyCode = key_codes.KeyCode;
pub const KeyMod = key_codes.KeyMod;
pub const KeyCodeChord = key_bindings.KeyCodeChord;
pub const KeyboardEvent = ui.event.KeyboardEvent;

/// Port of the upstream `IKeyboardEvent` shape. The terminal platform keeps
/// the Zig snake_case field names used by the existing keybinding service.
pub const IKeyboardEvent = struct {
    ctrl: bool,
    shift: bool,
    alt: bool,
    meta: bool,
    alt_graph: bool = false,
    key_code: KeyCode,
    code: []const u8 = "",
};

pub const StandardKeyboardEvent = struct {
    browser_event: KeyboardEvent,
    ctrl: bool,
    shift: bool,
    alt: bool,
    meta: bool,
    alt_graph: bool,
    key_code: KeyCode,
    code: []const u8,
    default_prevented: bool = false,
    as_keybinding: u32,
    as_key_code_chord: KeyCodeChord,

    pub fn init(source: KeyboardEvent) StandardKeyboardEvent {
        return initForOs(source, .Linux);
    }

    pub fn initForOs(source: KeyboardEvent, os: platform.OperatingSystem) StandardKeyboardEvent {
        const key_code: KeyCode = if (source.is_composing) .KEY_IN_COMPOSITION else extractKeyCode(source);
        const ctrl = source.ctrl_key or key_code == .Ctrl;
        const shift = source.shift_key or key_code == .Shift;
        const alt = source.alt_key or key_code == .Alt;
        const meta = source.meta_key or key_code == .Meta;

        var result = StandardKeyboardEvent{
            .browser_event = source,
            .ctrl = ctrl,
            .shift = shift,
            .alt = alt,
            .meta = meta,
            .alt_graph = source.getModifierState("AltGraph"),
            .key_code = key_code,
            .code = source.code,
            .as_keybinding = 0,
            .as_key_code_chord = undefined,
        };
        result.as_keybinding = result.computeKeybinding(os);
        result.as_key_code_chord = result.computeKeyCodeChord();
        return result;
    }

    pub fn preventDefault(self: *StandardKeyboardEvent) void {
        self.default_prevented = true;
        self.browser_event.preventDefault();
    }

    pub fn stopPropagation(self: *StandardKeyboardEvent) void {
        self.browser_event.stopPropagation();
    }

    pub fn toKeyCodeChord(self: *const StandardKeyboardEvent) KeyCodeChord {
        return self.as_key_code_chord;
    }

    pub fn equals(self: *const StandardKeyboardEvent, other: u32) bool {
        return self.as_keybinding == other;
    }

    /// The ported platform keybinding service consumes this subset.
    pub fn interface(self: *const StandardKeyboardEvent) IKeyboardEvent {
        return .{
            .ctrl = self.ctrl,
            .shift = self.shift,
            .alt = self.alt,
            .meta = self.meta,
            .alt_graph = self.alt_graph,
            .key_code = self.key_code,
            .code = self.code,
        };
    }

    fn computeKeybinding(self: *const StandardKeyboardEvent, os: platform.OperatingSystem) u32 {
        const key: KeyCode = if (key_codes.isModifierKey(self.key_code)) .Unknown else self.key_code;
        var result: u32 = 0;
        if (os == .Macintosh) {
            if (self.meta) result |= KeyMod.CtrlCmd;
            if (self.ctrl) result |= KeyMod.WinCtrl;
        } else {
            if (self.ctrl) result |= KeyMod.CtrlCmd;
            if (self.meta) result |= KeyMod.WinCtrl;
        }
        if (self.alt) result |= KeyMod.Alt;
        if (self.shift) result |= KeyMod.Shift;
        result |= @intCast(@backingInt(key));
        return result;
    }

    fn computeKeyCodeChord(self: *const StandardKeyboardEvent) KeyCodeChord {
        const key: KeyCode = if (key_codes.isModifierKey(self.key_code)) .Unknown else self.key_code;
        return KeyCodeChord.init(self.ctrl, self.shift, self.alt, self.meta, key);
    }
};

fn extractKeyCode(event: KeyboardEvent) KeyCode {
    if (event.char_code != 0) {
        // "keypress" events mostly. Upstream uppercases the produced
        // character before resolving it.
        if (event.char_code > 0x7f) return .Unknown;
        var buffer: [1]u8 = .{std.ascii.toUpper(@intCast(event.char_code))};
        return key_codes.KeyCodeUtils.fromString(buffer[0..]);
    }

    // Browser quirks for Pause/Break; retain the common cross-browser map.
    if (event.key_code == 3) return .PauseBreak;
    if (event.key_code >= key_codes.EVENT_KEY_CODE_MAP.len) return .Unknown;
    return key_codes.EVENT_KEY_CODE_MAP[@intCast(event.key_code)];
}

pub fn hasModifierKeys(key_status: anytype) bool {
    return key_status.ctrl_key or key_status.shift_key or key_status.alt_key or key_status.meta_key;
}
