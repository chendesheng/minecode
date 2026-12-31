//! Keyboard, mouse and focus events for the retained tree.
//!
//! The model is DOM-shaped but deliberately smaller: every node carries one
//! listener list, key and mouse events run through capture -> target -> bubble,
//! and focus moves use `focus`/`blur` (non-bubbling) plus `focusin`/`focusout`
//! (bubbling). There is no `Event` inheritance tree and no per-type `on*`
//! property; a listener is a struct of optional callbacks. Form controls add a
//! small bubbling `UiEvent` (`input`/`change`) with the same propagation flags.
//!
//! This follows the same split as the references:
//! - Lightpanda's `EventTarget`/`EventManager`: a listener list, capture and
//!   bubble passes, `stopPropagation`/`preventDefault`, and focus that sets
//!   `activeElement` before dispatching blur/focus.
//! - TermDOM's browser layer: focusable areas are connected and rendered,
//!   `tabindex` orders sequential navigation (positive first, then document
//!   order), and a removed subtree loses focus silently. A mouse press focuses
//!   the nearest focusable ancestor (or blurs), and mouse coordinates are
//!   terminal cells.
//!
//! We only have terminal input, so only `key_down` exists: a terminal reports
//! bytes, not key releases, and cannot report key repeat. Mouse motion is the
//! all-motion report a terminal sends in mode 1003: button-held motion drives
//! drags, and idle motion updates the document's hover target. The painter
//! applies `Element.hover_style` to that element and its ancestors. Style
//! declarations cascade without selectors or transitions. On a change of
//! target, mouse boundary events follow TermDOM resolvePendingHover and
//! WebKit EventHandler. The terminal has a single pointer and document.
//!
//! Terminals report presses but no click count, so the host stamps
//! `MouseEvent.detail` with `ClickTracker`. A left click whose count is even
//! then synthesizes the separate `dblclick` event, as browsers do; triple
//! clicks remain `click` with detail 3.

const std = @import("std");
const css = @import("../style/css.zig");
const dom = @import("dom.zig");
const style_mod = @import("../style/style.zig");

pub const Modifiers = packed struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    meta: bool = false,

    pub fn eql(a: Modifiers, b: Modifiers) bool {
        return @as(u4, @bitCast(a)) == @as(u4, @bitCast(b));
    }
};

/// A browser-shaped keyboard event. TermDOM builds the same shape from a
/// terminal's `WireKey` (`src/internal/input.ts`), so the workbench and the
/// ported keybinding/editor code can consume the DOM contract instead of a
/// terminal-only key union.
pub const KeyboardEvent = struct {
    pub const Type = enum { key_down, key_up, key_press };

    type: Type = .key_down,
    /// `KeyboardEvent.key`: a named key ("ArrowUp") or the produced character.
    key: []const u8 = "",
    /// `KeyboardEvent.code`: the physical key, US layout where the terminal
    /// only reports the produced character.
    code: []const u8 = "",
    /// Legacy `KeyboardEvent.keyCode`; `EVENT_KEY_CODE_MAP` maps this value.
    key_code: u32 = 0,
    char_code: u32 = 0,
    which: u32 = 0,
    location: u32 = 0,
    ctrl_key: bool = false,
    shift_key: bool = false,
    alt_key: bool = false,
    meta_key: bool = false,
    alt_graph_key: bool = false,
    is_composing: bool = false,
    repeat: bool = false,
    bubbles: bool = true,
    cancelable: bool = true,
    composed: bool = true,
    default_prevented: bool = false,
    propagation_stopped: bool = false,

    pub fn getModifierState(self: *const KeyboardEvent, modifier: []const u8) bool {
        if (std.mem.eql(u8, modifier, "AltGraph")) return self.alt_graph_key;
        if (std.mem.eql(u8, modifier, "Control")) return self.ctrl_key;
        if (std.mem.eql(u8, modifier, "Shift")) return self.shift_key;
        if (std.mem.eql(u8, modifier, "Alt")) return self.alt_key;
        if (std.mem.eql(u8, modifier, "Meta")) return self.meta_key;
        return false;
    }

    pub fn preventDefault(self: *KeyboardEvent) void {
        self.default_prevented = true;
    }

    pub fn stopPropagation(self: *KeyboardEvent) void {
        self.propagation_stopped = true;
    }
};

/// A decoded key. `text` carries a printable run (bulk typing or paste);
/// `char` carries one character, including control-modified characters.
pub const Key = union(enum) {
    text: []const u8,
    char: u21,
    enter,
    backspace,
    delete,
    insert,
    tab,
    backtab,
    escape,
    left,
    right,
    up,
    down,
    home,
    end,
    page_up,
    page_down,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    paste_start,
    paste_end,
};

const NamedKeyInfo = struct {
    key: []const u8,
    code: []const u8,
    key_code: u32,
};

fn namedKeyInfo(key: Key) ?NamedKeyInfo {
    return switch (key) {
        .enter => .{ .key = "Enter", .code = "Enter", .key_code = 13 },
        .tab => .{ .key = "Tab", .code = "Tab", .key_code = 9 },
        .backtab => .{ .key = "Tab", .code = "Tab", .key_code = 9 },
        .backspace => .{ .key = "Backspace", .code = "Backspace", .key_code = 8 },
        .escape => .{ .key = "Escape", .code = "Escape", .key_code = 27 },
        .left => .{ .key = "ArrowLeft", .code = "ArrowLeft", .key_code = 37 },
        .up => .{ .key = "ArrowUp", .code = "ArrowUp", .key_code = 38 },
        .right => .{ .key = "ArrowRight", .code = "ArrowRight", .key_code = 39 },
        .down => .{ .key = "ArrowDown", .code = "ArrowDown", .key_code = 40 },
        .home => .{ .key = "Home", .code = "Home", .key_code = 36 },
        .end => .{ .key = "End", .code = "End", .key_code = 35 },
        .insert => .{ .key = "Insert", .code = "Insert", .key_code = 45 },
        .delete => .{ .key = "Delete", .code = "Delete", .key_code = 46 },
        .page_up => .{ .key = "PageUp", .code = "PageUp", .key_code = 33 },
        .page_down => .{ .key = "PageDown", .code = "PageDown", .key_code = 34 },
        .f1 => .{ .key = "F1", .code = "F1", .key_code = 112 },
        .f2 => .{ .key = "F2", .code = "F2", .key_code = 113 },
        .f3 => .{ .key = "F3", .code = "F3", .key_code = 114 },
        .f4 => .{ .key = "F4", .code = "F4", .key_code = 115 },
        .f5 => .{ .key = "F5", .code = "F5", .key_code = 116 },
        .f6 => .{ .key = "F6", .code = "F6", .key_code = 117 },
        .f7 => .{ .key = "F7", .code = "F7", .key_code = 118 },
        .f8 => .{ .key = "F8", .code = "F8", .key_code = 119 },
        .f9 => .{ .key = "F9", .code = "F9", .key_code = 120 },
        .f10 => .{ .key = "F10", .code = "F10", .key_code = 121 },
        .f11 => .{ .key = "F11", .code = "F11", .key_code = 122 },
        .f12 => .{ .key = "F12", .code = "F12", .key_code = 123 },
        else => null,
    };
}

const letter_codes = [_][]const u8{
    "KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI",
    "KeyJ", "KeyK", "KeyL", "KeyM", "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR",
    "KeyS", "KeyT", "KeyU", "KeyV", "KeyW", "KeyX", "KeyY", "KeyZ",
};
const digit_codes = [_][]const u8{
    "Digit0", "Digit1", "Digit2", "Digit3", "Digit4",
    "Digit5", "Digit6", "Digit7", "Digit8", "Digit9",
};

/// The DOM `code` for a character on a US layout. A terminal reports the
/// produced character, not the physical key, so punctuation is a US-layout
/// guess and a character off the layout has no code. This mirrors TermDOM's
/// `getDOMCode`.
fn domCodeFor(codepoint: u21) ?[]const u8 {
    if (codepoint == ' ') return "Space";
    if (codepoint >= 'a' and codepoint <= 'z') return letter_codes[@intCast(codepoint - 'a')];
    if (codepoint >= 'A' and codepoint <= 'Z') return letter_codes[@intCast(codepoint - 'A')];
    if (codepoint >= '0' and codepoint <= '9') return digit_codes[@intCast(codepoint - '0')];
    return switch (codepoint) {
        '`', '~' => "Backquote",
        '-', '_' => "Minus",
        '=', '+' => "Equal",
        '[', '{' => "BracketLeft",
        ']', '}' => "BracketRight",
        '\\', '|' => "Backslash",
        ';', ':' => "Semicolon",
        '\'', '"' => "Quote",
        ',', '<' => "Comma",
        '.', '>' => "Period",
        '/', '?' => "Slash",
        '!' => "Digit1",
        '@' => "Digit2",
        '#' => "Digit3",
        '$' => "Digit4",
        '%' => "Digit5",
        '^' => "Digit6",
        '&' => "Digit7",
        '*' => "Digit8",
        '(' => "Digit9",
        ')' => "Digit0",
        else => null,
    };
}

/// The legacy `keyCode` a browser reports on keydown. A key's code is the
/// key's, not the produced character's: an uppercase letter still maps to its
/// letter key, and Shift+1 maps to Digit1. This mirrors TermDOM's
/// `getLegacyKeyCode`.
fn legacyKeyCodeFor(codepoint: u21) u32 {
    if (codepoint >= 'a' and codepoint <= 'z') return @intCast(codepoint - 32);
    if (codepoint >= 'A' and codepoint <= 'Z') return @intCast(codepoint);
    if (codepoint >= '0' and codepoint <= '9') return @intCast(codepoint);
    if (codepoint == ' ') return 32;
    const code = domCodeFor(codepoint) orelse return 0;
    if (std.mem.startsWith(u8, code, "Digit")) return code[5];
    if (std.mem.eql(u8, code, "Semicolon")) return 186;
    if (std.mem.eql(u8, code, "Equal")) return 187;
    if (std.mem.eql(u8, code, "Comma")) return 188;
    if (std.mem.eql(u8, code, "Minus")) return 189;
    if (std.mem.eql(u8, code, "Period")) return 190;
    if (std.mem.eql(u8, code, "Slash")) return 191;
    if (std.mem.eql(u8, code, "Backquote")) return 192;
    if (std.mem.eql(u8, code, "BracketLeft")) return 219;
    if (std.mem.eql(u8, code, "Backslash")) return 220;
    if (std.mem.eql(u8, code, "BracketRight")) return 221;
    if (std.mem.eql(u8, code, "Quote")) return 222;
    return 0;
}

fn infersShift(codepoint: u21) bool {
    if (codepoint >= 'A' and codepoint <= 'Z') return true;
    if (codepoint > 127) return false;
    return std.mem.indexOfScalar(u8, "~!@#$%^&*()_+{}|:\"<>?", @intCast(codepoint)) != null;
}

const ascii_key_bytes = blk: {
    var table: [128][1]u8 = undefined;
    for (&table, 0..) |*entry, index| entry[0] = @intCast(index);
    break :blk table;
};

fn asciiKey(codepoint: u21) []const u8 {
    if (codepoint > 127) return "";
    return ascii_key_bytes[@intCast(codepoint)][0..];
}

fn setCharacter(out: *KeyboardEvent, key_text: []const u8, codepoint: u21, mods: Modifiers) void {
    out.key = key_text;
    out.code = domCodeFor(codepoint) orelse "";
    out.key_code = legacyKeyCodeFor(codepoint);
    out.which = out.key_code;
    out.shift_key = mods.shift or infersShift(codepoint);
    out.ctrl_key = mods.ctrl;
    out.alt_key = mods.alt;
    out.meta_key = mods.meta;
}

/// Builds the browser-shaped keydown event for one decoded terminal key.
/// `key` is the DOM key name or produced character, matching TermDOM's
/// `WireKey`; `char`/keypress is the separate text phase.
pub fn keyboardEventFor(key: Key, mods: Modifiers) KeyboardEvent {
    var out = KeyboardEvent{
        .ctrl_key = mods.ctrl,
        .alt_key = mods.alt,
        .meta_key = mods.meta,
    };
    if (namedKeyInfo(key)) |named| {
        out.key = named.key;
        out.code = named.code;
        out.key_code = named.key_code;
        out.which = named.key_code;
        out.shift_key = mods.shift or key == .backtab;
        return out;
    }
    switch (key) {
        .char => |codepoint| setCharacter(&out, asciiKey(codepoint), codepoint, mods),
        .text => |text| {
            if (text.len == 1) {
                setCharacter(&out, text, text[0], mods);
            } else if (text.len > 1) {
                // A paste/IME text run is not one DOM key. The host delivers
                // it to the text surface without running keybindings.
                out.key = text;
                out.shift_key = mods.shift;
            }
        },
        else => {},
    }
    return out;
}

pub const Phase = enum { capture, target, bubble };

pub const KeyDefaultAction = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, *KeyEvent) bool,
};

pub const KeyKind = enum { down, up };

pub const KeyEvent = struct {
    /// True only while a native control is applying an uncanceled keydown.
    in_default_action: bool = false,
    kind: KeyKind = .down,
    key: Key,
    mods: Modifiers = .{},
    repeat: bool = false,
    is_composing: bool = false,
    /// Optional OS-reported DOM physical key code (e.g. "KeyA", "BracketLeft").
    /// When empty, `asKeyboardEvent()` falls back to US-layout inference.
    physical_code: []const u8 = "",
    /// Bracketed-paste content is text input, not a key press: the host must
    /// deliver it to the focused text surface without running keybindings or
    /// treating its first character as a shortcut.
    from_paste: bool = false,
    /// The node the event was dispatched to; the focused element or the root.
    target: ?*dom.Node = null,
    /// The document whose event path this event is following. `Window.windowOf`
    /// resolves the owning window from it.
    document: ?*dom.Document = null,
    /// The node whose listeners are running.
    current_target: ?*dom.Node = null,
    phase: Phase = .target,
    default_prevented: bool = false,
    propagation_stopped: bool = false,
    immediate_stopped: bool = false,
    /// Terminal adaptation of the custom properties on Workbench
    /// `SelectionKeyboardEvent` (`getSelectionKeyboardEvent`). Browser code
    /// passes these on a KeyboardEvent used to programmatically select a list
    /// row; the terminal carries them on its key event so command paths can
    /// keep the same metadata. This packs into the key event's existing tail
    /// padding so decoding a mouse stream allocates the same bytes as before.
    selection_flags: u5 = 0,

    /// Start delivery of a decoded sample. The same storage may have been
    /// used for a previous keydown. Keep the payload and custom properties.
    pub fn prepareForDispatch(self: *KeyEvent, document: ?*dom.Document, receiver: ?*dom.Node) void {
        self.in_default_action = false;
        self.target = receiver;
        self.document = document;
        self.current_target = null;
        self.phase = .target;
        self.default_prevented = false;
        self.propagation_stopped = false;
        self.immediate_stopped = false;
    }

    fn encodeSelectionOptionalBool(value: ?bool) u2 {
        return if (value) |present| if (present) 2 else 1 else 0;
    }

    fn decodeSelectionOptionalBool(value: u2) ?bool {
        return switch (value) {
            1 => false,
            2 => true,
            else => null,
        };
    }

    pub fn selectionPreserveFocus(self: *const KeyEvent) ?bool {
        return decodeSelectionOptionalBool(@truncate(self.selection_flags));
    }

    pub fn selectionPinned(self: *const KeyEvent) ?bool {
        return decodeSelectionOptionalBool(@truncate(self.selection_flags >> 2));
    }

    pub fn selectionForceEvent(self: *const KeyEvent) bool {
        return (self.selection_flags & 16) != 0;
    }

    pub fn setSelectionMetadata(self: *KeyEvent, preserve_focus: ?bool, pinned: ?bool, force_event: bool) void {
        self.selection_flags = @as(u5, encodeSelectionOptionalBool(preserve_focus)) |
            (@as(u5, encodeSelectionOptionalBool(pinned)) << 2) |
            (if (force_event) @as(u5, 16) else 0);
    }

    pub fn preventDefault(self: *KeyEvent) void {
        self.default_prevented = true;
    }

    pub fn stopPropagation(self: *KeyEvent) void {
        self.propagation_stopped = true;
    }

    pub fn stopImmediatePropagation(self: *KeyEvent) void {
        self.propagation_stopped = true;
        self.immediate_stopped = true;
    }

    /// The browser-shaped keyboard event for this key event. The text phase
    /// (keypress/beforeinput) is separate.
    pub fn asKeyboardEvent(self: *const KeyEvent) KeyboardEvent {
        var ev = keyboardEventFor(self.key, self.mods);
        ev.type = if (self.kind == .up) .key_up else .key_down;
        ev.repeat = self.repeat;
        ev.is_composing = self.is_composing;
        if (self.physical_code.len != 0) ev.code = self.physical_code;
        return ev;
    }
};

pub const CompositionKind = enum { start, update, end };

/// IME composition lifecycle event (`compositionstart` / `compositionupdate` /
/// `compositionend`), dispatched capture -> target -> bubble on the focused
/// element.
pub const CompositionEvent = struct {
    kind: CompositionKind,
    /// Current marked (preedit) UTF-8 text on `update`, or committed text on `end`.
    data: []const u8 = "",
    /// Selected clause byte range inside `data` (for thick-underline feedback).
    selected_start: usize = 0,
    selected_end: usize = 0,
    target: ?*dom.Node = null,
    document: ?*dom.Document = null,
    current_target: ?*dom.Node = null,
    phase: Phase = .target,
    default_prevented: bool = false,
    propagation_stopped: bool = false,
    immediate_stopped: bool = false,

    pub fn preventDefault(self: *CompositionEvent) void {
        self.default_prevented = true;
    }

    pub fn stopPropagation(self: *CompositionEvent) void {
        self.propagation_stopped = true;
    }

    pub fn stopImmediatePropagation(self: *CompositionEvent) void {
        self.propagation_stopped = true;
        self.immediate_stopped = true;
    }
};

pub const FocusEvent = struct {
    target: ?*dom.Node = null,
    document: ?*dom.Document = null,
    current_target: ?*dom.Node = null,
    related_target: ?*dom.Node = null,
    /// `target` for focus/blur; `capture`/`bubble` for focusin/focusout.
    phase: Phase = .target,
    /// Focus events are not cancelable, but focusin/focusout bubble and can be
    /// stopped like any other bubbling event.
    propagation_stopped: bool = false,
    immediate_stopped: bool = false,

    pub fn stopPropagation(self: *FocusEvent) void {
        self.propagation_stopped = true;
    }

    pub fn stopImmediatePropagation(self: *FocusEvent) void {
        self.propagation_stopped = true;
        self.immediate_stopped = true;
    }
};

pub const UiEventKind = enum { input, change, toggle };

/// Value-change events bubble. A disclosure toggle only captures and
/// runs at the target. A user changing a select's selection dispatches `input` and
/// then `change` on the select element, both of which bubble like their DOM
/// counterparts; programmatic `selectedIndex`/`value` changes do not fire.
pub const UiEvent = struct {
    kind: UiEventKind,
    target: ?*dom.Node = null,
    document: ?*dom.Document = null,
    current_target: ?*dom.Node = null,
    phase: Phase = .target,
    default_prevented: bool = false,
    propagation_stopped: bool = false,
    immediate_stopped: bool = false,

    pub fn preventDefault(self: *UiEvent) void {
        self.default_prevented = true;
    }

    pub fn stopPropagation(self: *UiEvent) void {
        self.propagation_stopped = true;
    }

    pub fn stopImmediatePropagation(self: *UiEvent) void {
        self.propagation_stopped = true;
        self.immediate_stopped = true;
    }
};

/// The button a mouse event names. A SGR release names the button that was
/// released, not `none`, and motion names the button held during the drag.
pub const MouseButton = enum { none, left, middle, right };

pub const MouseBoundary = enum { out, leave, over, enter };
pub const MouseKind = enum { down, move, up, click, dblclick, wheel, cancel };
pub const WheelMode = enum(u1) { line, pixel };

/// A mouse event in viewport coordinates. TUI callers populate zero-based cell
/// coordinates (`x`, `y`); GUI callers also populate sub-pixel logical
/// coordinates (`client_x`, `client_y`, `has_client_coords = true`) and smooth
/// pixel wheel deltas (`wheel_mode = .pixel`).
pub const MouseEvent = struct {
    kind: MouseKind = .down,
    /// Window input and its derived events carry the browser's isTrusted
    /// distinction. Explicit DOM dispatch clears it, even on a copy.
    is_trusted: bool = false,
    /// Boundary events derive from motion. Keep them distinct from the
    /// decoded sample so a terminal driver cannot inject a partial crossing.
    boundary: ?MouseBoundary = null,
    related_target: ?*dom.Node = null,
    x: usize = 0,
    y: usize = 0,
    client_x: f32 = 0,
    client_y: f32 = 0,
    has_client_coords: bool = false,
    button: MouseButton = .none,
    mods: Modifiers = .{},
    /// UI Events' click count: 1 for a single click, 2 for a double click,
    /// 3 for a triple click, and so on. Motion, wheel and programmatic events
    /// carry 0. A terminal reports no count, so a host derives it with
    /// `ClickTracker` and stamps it before dispatching.
    detail: usize = 0,
    /// Wheel distance in lines (TermDOM reports three lines per notch). Positive
    /// scrolls down or right.
    delta_x: i32 = 0,
    delta_y: i32 = 0,
    wheel_mode: WheelMode = .line,
    wheel_delta_x_px: f32 = 0,
    wheel_delta_y_px: f32 = 0,
    /// The node hit by the pointer.
    target: ?*dom.Node = null,
    /// The document whose event path this event is following.
    document: ?*dom.Document = null,
    /// The node whose listeners are running.
    current_target: ?*dom.Node = null,
    phase: Phase = .target,
    default_prevented: bool = false,
    propagation_stopped: bool = false,
    immediate_stopped: bool = false,

    pub fn logicalX(self: *const MouseEvent) style_mod.LayoutUnit {
        if (self.has_client_coords) return style_mod.LayoutUnit.fromFloat(self.client_x);
        return style_mod.LayoutUnit.fromUsize(self.x).add(style_mod.LayoutUnit.half);
    }

    pub fn logicalY(self: *const MouseEvent) style_mod.LayoutUnit {
        if (self.has_client_coords) return style_mod.LayoutUnit.fromFloat(self.client_y);
        return style_mod.LayoutUnit.fromUsize(self.y).add(style_mod.LayoutUnit.half);
    }

    pub fn preventDefault(self: *MouseEvent) void {
        if (self.kind != .cancel) self.default_prevented = true;
    }

    pub fn stopPropagation(self: *MouseEvent) void {
        self.propagation_stopped = true;
    }

    pub fn stopImmediatePropagation(self: *MouseEvent) void {
        self.propagation_stopped = true;
        self.immediate_stopped = true;
    }
};

/// UI Events' click count for a terminal pointer. A terminal reports presses
/// but no count, so the host stamps `MouseEvent.detail` before dispatching.
/// Consecutive presses count only at the same cell, with the same button and
/// within `interval_ms`; modifiers do not reset the count. This matches the
/// terminal input layer TermDOM uses.
pub const ClickTracker = struct {
    pub const default_interval_ms: i64 = 500;

    interval_ms: i64 = default_interval_ms,
    count: usize = 0,
    last_x: usize = 0,
    last_y: usize = 0,
    last_time_ms: i64 = 0,
    last_button: MouseButton = .none,
    has_last: bool = false,

    /// Records a press and returns its click count.
    pub fn press(self: *ClickTracker, now_ms: i64, x: usize, y: usize, button: MouseButton) usize {
        const consecutive = self.has_last and
            button == self.last_button and
            x == self.last_x and
            y == self.last_y and
            now_ms >= self.last_time_ms and
            now_ms - self.last_time_ms <= self.interval_ms;
        if (consecutive and self.count != std.math.maxInt(usize)) {
            self.count += 1;
        } else {
            self.count = 1;
        }
        self.last_x = x;
        self.last_y = y;
        self.last_time_ms = now_ms;
        self.last_button = button;
        self.has_last = true;
        return self.count;
    }

    /// The count of the most recent press, or 0 before the first one.
    pub fn current(self: *const ClickTracker) usize {
        return self.count;
    }

    /// Stamps a decoded terminal event. A host calls this before routing.
    pub fn stamp(self: *ClickTracker, now_ms: i64, event: *MouseEvent) void {
        switch (event.kind) {
            .down => event.detail = self.press(now_ms, event.x, event.y, event.button),
            .up => event.detail = self.count,
            .move, .wheel, .cancel => event.detail = 0,
            .click, .dblclick => {},
        }
    }

    pub fn reset(self: *ClickTracker) void {
        self.* = .{};
    }
};

/// A listener callback plus the optional context passed back to it.
///
/// Key, mouse, input/change and focusin/focusout listeners run in the capture
/// or bubble pass according to `capture`; a mouse listener runs only for its
/// own event kind. Focus callbacks run on the target only for `focus`/`blur`;
/// `focus_in` and `focus_out` additionally capture and bubble through
/// ancestors.
pub const Listener = struct {
    context: ?*anyopaque = null,
    capture: bool = false,
    key_down: ?*const fn (context: ?*anyopaque, event: *KeyEvent) void = null,
    key_up: ?*const fn (context: ?*anyopaque, event: *KeyEvent) void = null,
    composition_start: ?*const fn (context: ?*anyopaque, event: *CompositionEvent) void = null,
    composition_update: ?*const fn (context: ?*anyopaque, event: *CompositionEvent) void = null,
    composition_end: ?*const fn (context: ?*anyopaque, event: *CompositionEvent) void = null,
    mouse_down: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    mouse_move: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    mouse_out: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    mouse_leave: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    mouse_over: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    mouse_enter: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    mouse_up: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    pointer_cancel: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    click: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    dblclick: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    wheel: ?*const fn (context: ?*anyopaque, event: *MouseEvent) void = null,
    focus: ?*const fn (context: ?*anyopaque, event: *FocusEvent) void = null,
    blur: ?*const fn (context: ?*anyopaque, event: *FocusEvent) void = null,
    focus_in: ?*const fn (context: ?*anyopaque, event: *FocusEvent) void = null,
    focus_out: ?*const fn (context: ?*anyopaque, event: *FocusEvent) void = null,
    input: ?*const fn (context: ?*anyopaque, event: *UiEvent) void = null,
    change: ?*const fn (context: ?*anyopaque, event: *UiEvent) void = null,
    toggle: ?*const fn (context: ?*anyopaque, event: *UiEvent) void = null,

    /// DOM `removeEventListener` identity: same callback, context and phase.
    pub fn eql(a: Listener, b: Listener) bool {
        return a.context == b.context and
            a.capture == b.capture and
            a.key_down == b.key_down and
            a.key_up == b.key_up and
            a.composition_start == b.composition_start and
            a.composition_update == b.composition_update and
            a.composition_end == b.composition_end and
            a.mouse_down == b.mouse_down and
            a.mouse_move == b.mouse_move and
            a.mouse_out == b.mouse_out and
            a.mouse_leave == b.mouse_leave and
            a.mouse_over == b.mouse_over and
            a.mouse_enter == b.mouse_enter and
            a.mouse_up == b.mouse_up and
            a.pointer_cancel == b.pointer_cancel and
            a.click == b.click and
            a.dblclick == b.dblclick and
            a.wheel == b.wheel and
            a.focus == b.focus and
            a.blur == b.blur and
            a.focus_in == b.focus_in and
            a.focus_out == b.focus_out and
            a.input == b.input and
            a.change == b.change and
            a.toggle == b.toggle;
    }
};

/// One entry in a node's listener list. Removing a listener marks the entry
/// removed instead of shifting the list, so a dispatch in progress keeps valid
/// indices while handlers add or remove listeners. Entries are arena-owned with
/// the node's backing list.
pub const ListenerEntry = struct {
    listener: Listener,
    removed: bool = false,
};

/// Iterates the entries that were present when the dispatch reached the node.
/// Entries appended during dispatch are not visited; removed entries are
/// skipped.
pub const ListenerIterator = struct {
    rare: ?*const dom.NodeRareData,
    generation: dom.Document.Generation,
    index: usize = 0,
    end: usize,

    pub fn init(node: *dom.Node) ListenerIterator {
        const rare = node.rareData() orelse return .{
            .rare = null,
            .generation = .{},
            .end = 0,
        };
        return fromRare(node, rare);
    }

    pub fn fromRare(node: *dom.Node, rare: *const dom.NodeRareData) ListenerIterator {
        return .{
            .rare = rare,
            .generation = node.ownerDocument().currentGeneration(),
            .end = rare.listeners.items.len,
        };
    }

    pub fn next(self: *ListenerIterator) ?Listener {
        const rare = self.rare orelse return null;
        if (!self.generation.isCurrent()) return null;
        const items = rare.listeners.items;
        while (self.index < self.end and self.index < items.len) {
            const entry = items[self.index];
            self.index += 1;
            if (!entry.removed) return entry.listener;
        }
        return null;
    }
};

pub const FocusDirection = enum { forward, backward };

/// Dispatches a key event to the active element, or to the root when nothing
/// is focused (the browser's body fallback). Returns the event after dispatch,
/// including its final target and whether a listener prevented the default
/// action.
pub fn dispatchKey(document: *dom.Document, key: Key, mods: Modifiers) KeyEvent {
    var event = KeyEvent{ .key = key, .mods = mods };
    dispatchEvent(document, &event);
    return event;
}

pub fn dispatchKeyUp(document: *dom.Document, key: Key, mods: Modifiers) KeyEvent {
    var event = KeyEvent{ .kind = .up, .key = key, .mods = mods };
    dispatchEvent(document, &event);
    return event;
}

/// Dispatches an IME composition event (`start`, `update`, `end`) to the active
/// element (or root fallback) through capture -> target -> bubble.
pub fn dispatchComposition(document: *dom.Document, event: *CompositionEvent) bool {
    const target = activeElement(document) orelse return false;
    const lifetime = document.currentGeneration();
    _ = target.retain();
    defer if (lifetime.isCurrent()) target.release();
    event.target = target;
    event.document = document;
    event.current_target = null;
    event.phase = .target;
    event.default_prevented = false;
    event.propagation_stopped = false;
    event.immediate_stopped = false;

    if (!event.propagation_stopped) invokeCompositionListenerEntries(&document.window_listeners, event, true);
    if (!lifetime.isCurrent()) return false;
    if (!event.propagation_stopped) invokeCompositionListenerEntries(&document.document_listeners, event, true);
    if (!lifetime.isCurrent()) return false;
    if (document.active_capture_listeners != 0) {
        dispatchCompositionCapture(target, event, lifetime);
        if (!lifetime.isCurrent()) return false;
    }
    if (!event.propagation_stopped) dispatchCompositionAtTarget(target, event);
    if (!lifetime.isCurrent()) return false;
    if (!event.propagation_stopped) dispatchCompositionBubble(target, event, lifetime);
    if (!lifetime.isCurrent()) return false;
    if (!event.propagation_stopped) invokeCompositionListenerEntries(&document.document_listeners, event, false);
    if (!lifetime.isCurrent()) return false;
    if (!event.propagation_stopped) invokeCompositionListenerEntries(&document.window_listeners, event, false);
    return event.default_prevented or event.propagation_stopped;
}

fn invokeCompositionListener(listener: Listener, event: *CompositionEvent) void {
    const handler = switch (event.kind) {
        .start => listener.composition_start,
        .update => listener.composition_update,
        .end => listener.composition_end,
    } orelse return;
    handler(listener.context, event);
}

fn invokeCompositionListenerEntries(entries: *const std.ArrayList(ListenerEntry), event: *CompositionEvent, capture: bool) void {
    const end = entries.items.len;
    var index: usize = 0;
    while (index < end and index < entries.items.len) : (index += 1) {
        const entry = entries.items[index];
        if (entry.removed) continue;
        if (entry.listener.capture != capture) continue;
        if (event.immediate_stopped) return;
        invokeCompositionListener(entry.listener, event);
    }
}

fn dispatchCompositionCapture(target: *dom.Node, event: *CompositionEvent, lifetime: dom.Document.Generation) void {
    var ancestors: [max_stack_ancestors]*dom.Node = undefined;
    var count: usize = 0;
    var any_listeners = false;
    var cur = target.parent;
    while (cur) |node| : (cur = node.parent) {
        if (count == max_stack_ancestors) return;
        ancestors[count] = node;
        count += 1;
        if (node.bits.has_listeners) any_listeners = true;
    }
    if (!any_listeners) return;
    for (ancestors[0..count]) |node| _ = node.retain();
    defer if (lifetime.isCurrent()) {
        for (ancestors[0..count]) |node| node.release();
    };
    var i = count;
    while (i > 0) {
        i -= 1;
        if (!lifetime.isCurrent() or event.propagation_stopped) return;
        const node = ancestors[i];
        if (!node.bits.has_listeners) continue;
        const rare = node.rareData() orelse continue;
        event.current_target = node;
        event.phase = .capture;
        var listeners = ListenerIterator.fromRare(node, rare);
        while (listeners.next()) |listener| {
            if (event.immediate_stopped) return;
            if (!listener.capture) continue;
            invokeCompositionListener(listener, event);
        }
    }
}

fn dispatchCompositionAtTarget(target: *dom.Node, event: *CompositionEvent) void {
    if (!target.bits.has_listeners) return;
    const rare = target.rareData() orelse return;
    if (rare.listeners.items.len == 0) return;
    event.current_target = target;
    event.phase = .target;
    var listeners = ListenerIterator.fromRare(target, rare);
    while (listeners.next()) |listener| {
        if (event.immediate_stopped) return;
        invokeCompositionListener(listener, event);
    }
}

fn dispatchCompositionBubble(target: *dom.Node, event: *CompositionEvent, lifetime: dom.Document.Generation) void {
    var current = target.parent;
    while (current) |node| {
        if (event.propagation_stopped) return;
        if (!node.bits.has_listeners) {
            current = node.parent;
            continue;
        }
        const rare = node.rareData() orelse {
            current = node.parent;
            continue;
        };
        if (rare.listeners.items.len == 0) {
            current = node.parent;
            continue;
        }
        event.current_target = node;
        event.phase = .bubble;
        _ = node.retain();
        var listeners = ListenerIterator.fromRare(node, rare);
        while (listeners.next()) |listener| {
            if (event.immediate_stopped) break;
            if (listener.capture) continue;
            invokeCompositionListener(listener, event);
        }
        if (!lifetime.isCurrent()) return;
        current = node.parent;
        node.release();
    }
}

/// Dispatches an already constructed key event, as `dispatchKey` does. This is
/// how a host forwards a decoded terminal event and can inspect the flags the
/// listeners set. The propagation flags are reset before the dispatch.
pub fn dispatchEvent(document: *dom.Document, event: *KeyEvent) void {
    _ = dispatchEventInFocusScope(document, event, null);
}

/// Dispatch a control event at its target.
pub fn dispatchUiEvent(target: *dom.Node, kind: UiEventKind) void {
    const doc = target.ownerDocument();
    const lifetime = doc.currentGeneration();
    _ = target.retain();
    defer if (lifetime.isCurrent()) target.release();
    var event = UiEvent{ .kind = kind, .target = target, .document = doc };
    event.current_target = null;
    event.phase = .target;
    event.default_prevented = false;
    event.propagation_stopped = false;
    event.immediate_stopped = false;

    if (!event.propagation_stopped) invokeUiListenerEntries(&doc.window_listeners, &event, true);
    if (!lifetime.isCurrent()) return;
    if (!event.propagation_stopped) invokeUiListenerEntries(&doc.document_listeners, &event, true);
    if (!lifetime.isCurrent()) return;
    if (doc.active_capture_listeners != 0) {
        dispatchUiCapture(target, &event, lifetime);
        if (!lifetime.isCurrent()) return;
    }
    if (!event.propagation_stopped) dispatchUiAtTarget(target, &event);
    if (!lifetime.isCurrent()) return;
    if (!event.propagation_stopped and kind != .toggle) dispatchUiBubble(target, &event, lifetime);
    if (!lifetime.isCurrent()) return;
    if (!event.propagation_stopped and kind != .toggle) invokeUiListenerEntries(&doc.document_listeners, &event, false);
    if (!lifetime.isCurrent()) return;
    if (!event.propagation_stopped and kind != .toggle) invokeUiListenerEntries(&doc.window_listeners, &event, false);
}

/// The user changed a form control's value: fire `input` and then `change`,
/// in that order, as browsers do for selects.
pub fn dispatchInputChange(target: *dom.Node) void {
    const lifetime = target.ownerDocument().currentGeneration();
    _ = target.retain();
    defer if (lifetime.isCurrent()) target.release();
    dispatchUiEvent(target, .input);
    if (!lifetime.isCurrent()) return;
    dispatchUiEvent(target, .change);
}

const max_stack_ancestors = 64;

fn dispatchUiCapture(target: *dom.Node, event: *UiEvent, lifetime: dom.Document.Generation) void {
    var ancestors: [max_stack_ancestors]*dom.Node = undefined;
    var count: usize = 0;
    var any_listeners = false;
    var cur = target.parent;
    while (cur) |node| : (cur = node.parent) {
        if (count == max_stack_ancestors) {
            dispatchUiCaptureRecursive(target, event, lifetime);
            return;
        }
        ancestors[count] = node;
        count += 1;
        if (node.bits.has_listeners) any_listeners = true;
    }
    if (!any_listeners) return;
    for (ancestors[0..count]) |node| _ = node.retain();
    defer if (lifetime.isCurrent()) {
        for (ancestors[0..count]) |node| node.release();
    };
    var i = count;
    while (i > 0) {
        i -= 1;
        if (!lifetime.isCurrent() or event.propagation_stopped) return;
        const node = ancestors[i];
        if (!node.bits.has_listeners) continue;
        event.current_target = node;
        event.phase = .capture;
        invokeUiListeners(node, event, true);
    }
}

fn dispatchUiCaptureRecursive(node: *dom.Node, event: *UiEvent, lifetime: dom.Document.Generation) void {
    _ = node.retain();
    defer if (lifetime.isCurrent()) node.release();
    if (node.parent) |parent| {
        dispatchUiCaptureRecursive(parent, event, lifetime);
        if (!lifetime.isCurrent()) return;
        if (event.propagation_stopped) return;
    }
    if (node == event.target or !node.bits.has_listeners) return;
    event.current_target = node;
    event.phase = .capture;
    invokeUiListeners(node, event, true);
}

fn dispatchUiAtTarget(target: *dom.Node, event: *UiEvent) void {
    if (!target.bits.has_listeners) return;
    const rare = target.rareData() orelse return;
    if (rare.listeners.items.len == 0) return;
    event.current_target = target;
    event.phase = .target;
    var listeners = ListenerIterator.fromRare(target, rare);
    while (listeners.next()) |listener| {
        if (event.immediate_stopped) return;
        invokeUiListener(listener, event);
    }
}

fn dispatchUiBubble(target: *dom.Node, event: *UiEvent, lifetime: dom.Document.Generation) void {
    var current = target.parent;
    while (current) |node| {
        if (event.propagation_stopped) return;
        if (!node.bits.has_listeners) {
            current = node.parent;
            continue;
        }
        const rare = node.rareData() orelse {
            current = node.parent;
            continue;
        };
        if (rare.listeners.items.len == 0) {
            current = node.parent;
            continue;
        }
        event.current_target = node;
        event.phase = .bubble;
        _ = node.retain();
        invokeUiListenersRare(node, rare, event, false);
        if (!lifetime.isCurrent()) return;
        current = node.parent;
        node.release();
    }
}

fn invokeUiListeners(node: *dom.Node, event: *UiEvent, capture: bool) void {
    const rare = node.rareData() orelse return;
    invokeUiListenersRare(node, rare, event, capture);
}

fn invokeUiListenersRare(node: *dom.Node, rare: *const dom.NodeRareData, event: *UiEvent, capture: bool) void {
    if (rare.listeners.items.len == 0) return;
    var listeners = ListenerIterator.fromRare(node, rare);
    while (listeners.next()) |listener| {
        if (event.immediate_stopped) return;
        if (listener.capture != capture) continue;
        invokeUiListener(listener, event);
    }
}

fn invokeUiListener(listener: Listener, event: *UiEvent) void {
    const handler = switch (event.kind) {
        .input => listener.input,
        .change => listener.change,
        .toggle => listener.toggle,
    } orelse return;
    handler(listener.context, event);
}

fn invokeUiListenerEntries(entries: *const std.ArrayList(ListenerEntry), event: *UiEvent, capture: bool) void {
    const end = entries.items.len;
    var index: usize = 0;
    while (index < end and index < entries.items.len) : (index += 1) {
        const entry = entries.items[index];
        if (entry.removed) continue;
        if (entry.listener.capture != capture) continue;
        if (event.immediate_stopped) return;
        invokeUiListener(entry.listener, event);
    }
}

/// The same event dispatch, with a native focus-scope boundary. Like WebKit's
/// focus controller, a scope without a next stop yields to its outer owner
/// before wrapping. TermDOM likewise lets focus leave a completed sequence.
pub fn dispatchEventInFocusScope(document: *dom.Document, event: *KeyEvent, scope: ?*dom.Node) bool {
    return dispatchKeyAt(document, activeElement(document), event, scope, true);
}

/// EventTarget.dispatchEvent uses the receiver as the target. A synthetic
/// key follows the same path without running the native keyboard defaults
/// (such as moving focus on Tab or copying a selection).
pub fn dispatchSyntheticKey(target: *dom.Node, event: *KeyEvent) bool {
    _ = dispatchKeyAt(target.ownerDocument(), target, event, null, false);
    return !event.default_prevented;
}

fn invokeKeyListener(listener: Listener, event: *KeyEvent) void {
    const handler = switch (event.kind) {
        .down => listener.key_down,
        .up => listener.key_up,
    } orelse return;
    handler(listener.context, event);
}

fn invokeKeyListenerEntries(entries: *const std.ArrayList(ListenerEntry), event: *KeyEvent, capture: bool) void {
    const end = entries.items.len;
    var index: usize = 0;
    while (index < end and index < entries.items.len) : (index += 1) {
        const entry = entries.items[index];
        if (entry.removed) continue;
        if (entry.listener.capture != capture) continue;
        invokeKeyListener(entry.listener, event);
        if (event.immediate_stopped) return;
    }
}

fn dispatchKeyAt(document: *dom.Document, receiver: ?*dom.Node, event: *KeyEvent, scope: ?*dom.Node, native: bool) bool {
    event.prepareForDispatch(document, receiver);

    const target = event.target orelse return false;
    const lifetime = target.ownerDocument().currentGeneration();
    _ = target.retain();
    defer if (lifetime.isCurrent()) target.release();
    defer {
        event.current_target = null;
        if (!lifetime.isCurrent() or !isConnected(document, target)) event.target = null;
    }
    if (scope) |root| _ = root.retain();
    defer if (lifetime.isCurrent()) {
        if (scope) |root| root.release();
    };
    if (scope) |root| {
        if (!isWithinScope(target, root)) return false;
    }
    if (!event.propagation_stopped) invokeKeyListenerEntries(&document.window_listeners, event, true);
    if (!lifetime.isCurrent()) return false;
    if (!event.propagation_stopped) invokeKeyListenerEntries(&document.document_listeners, event, true);
    if (!lifetime.isCurrent()) return false;
    if (event.kind == .down) if (document.selection_clipboard orelse document.copy_support.clipboard) |clipboard| {
        if (native and document.text_selection.handleKey(document, event, clipboard)) return true;
    };
    if (document.active_capture_listeners != 0) {
        dispatchCapture(target, event, lifetime);
        if (!lifetime.isCurrent()) return false;
    }
    if (!event.propagation_stopped) dispatchAtTarget(target, event);
    if (!lifetime.isCurrent()) return false;
    if (!event.propagation_stopped) dispatchBubble(target, event, lifetime);
    if (!lifetime.isCurrent()) return false;
    if (!event.propagation_stopped) invokeKeyListenerEntries(&document.document_listeners, event, false);
    if (!lifetime.isCurrent()) return false;
    if (!event.propagation_stopped) invokeKeyListenerEntries(&document.window_listeners, event, false);
    if (!lifetime.isCurrent()) return false;
    const default_handled = if (event.kind == .down and native and !event.default_prevented) runDefaultAction(document, event, scope) else false;
    return event.default_prevented or event.propagation_stopped or default_handled;
}

fn isWithinScope(node: *dom.Node, scope: *dom.Node) bool {
    var current: ?*dom.Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate == scope) return true;
    }
    return false;
}

fn dispatchCapture(target: *dom.Node, event: *KeyEvent, lifetime: dom.Document.Generation) void {
    var ancestors: [max_stack_ancestors]*dom.Node = undefined;
    var count: usize = 0;
    var any_listeners = false;
    var cur = target.parent;
    while (cur) |node| : (cur = node.parent) {
        if (count == max_stack_ancestors) {
            dispatchCaptureRecursive(target, event, lifetime);
            return;
        }
        ancestors[count] = node;
        count += 1;
        if (node.bits.has_listeners) any_listeners = true;
    }
    if (!any_listeners) return;
    for (ancestors[0..count]) |node| _ = node.retain();
    defer if (lifetime.isCurrent()) {
        for (ancestors[0..count]) |node| node.release();
    };
    var i = count;
    while (i > 0) {
        i -= 1;
        if (!lifetime.isCurrent() or event.propagation_stopped) return;
        const node = ancestors[i];
        if (!node.bits.has_listeners) continue;
        event.current_target = node;
        event.phase = .capture;
        invokeKeyListeners(node, event, true);
    }
}

fn dispatchCaptureRecursive(node: *dom.Node, event: *KeyEvent, lifetime: dom.Document.Generation) void {
    _ = node.retain();
    defer if (lifetime.isCurrent()) node.release();
    if (node.parent) |parent| {
        dispatchCaptureRecursive(parent, event, lifetime);
        if (!lifetime.isCurrent()) return;
        if (event.propagation_stopped) return;
    }
    if (node == event.target or !node.bits.has_listeners) return;
    event.current_target = node;
    event.phase = .capture;
    invokeKeyListeners(node, event, true);
}

fn dispatchAtTarget(target: *dom.Node, event: *KeyEvent) void {
    if (!target.bits.has_listeners) return;
    const rare = target.rareData() orelse return;
    if (rare.listeners.items.len == 0) return;
    event.current_target = target;
    event.phase = .target;
    // DOM dispatch invokes the target's listeners once, in registration order
    // and regardless of `capture`. `stopPropagation` on the target therefore
    // does not silence the remaining target listeners; only immediate
    // propagation does.
    var listeners = ListenerIterator.fromRare(target, rare);
    while (listeners.next()) |listener| {
        if (event.immediate_stopped) return;
        invokeKeyListener(listener, event);
    }
}

fn dispatchBubble(target: *dom.Node, event: *KeyEvent, lifetime: dom.Document.Generation) void {
    var current = target.parent;
    while (current) |node| {
        if (event.propagation_stopped) return;
        if (!node.bits.has_listeners) {
            current = node.parent;
            continue;
        }
        const rare = node.rareData() orelse {
            current = node.parent;
            continue;
        };
        if (rare.listeners.items.len == 0) {
            current = node.parent;
            continue;
        }
        event.current_target = node;
        event.phase = .bubble;
        _ = node.retain();
        invokeKeyListenersRare(node, rare, event, false);
        if (!lifetime.isCurrent()) return;
        current = node.parent;
        node.release();
    }
}

fn invokeKeyListeners(node: *dom.Node, event: *KeyEvent, capture: bool) void {
    const rare = node.rareData() orelse return;
    invokeKeyListenersRare(node, rare, event, capture);
}

fn invokeKeyListenersRare(node: *dom.Node, rare: *const dom.NodeRareData, event: *KeyEvent, capture: bool) void {
    if (rare.listeners.items.len == 0) return;
    var listeners = ListenerIterator.fromRare(node, rare);
    while (listeners.next()) |listener| {
        if (event.immediate_stopped) return;
        if (listener.capture != capture) continue;
        invokeKeyListener(listener, event);
    }
}

// WebKit EventDispatcher calls default handlers from the target outwards.
// Like TermDOM, a control can claim a native key before Tab moves focus.
// A handler may remove its subtree or replace the whole document.
fn runControlDefaults(document: *dom.Document, event: *KeyEvent, scope: ?*dom.Node) bool {
    const target = event.target orelse return false;
    const lifetime = document.currentGeneration();
    event.current_target = null;
    event.in_default_action = true;
    defer event.in_default_action = false;

    var current: ?*dom.Node = target;
    while (current) |node| {
        if (node.rareData()) |rare| {
            if (rare.key_default) |action| {
                _ = node.retain();
                const handled = action.run(action.context, event);
                if (!lifetime.isCurrent()) return true;
                const connected = isConnected(document, node);
                node.release();
                if (handled or event.default_prevented or !connected) return true;
            }
        }
        if (node == scope) break;
        current = node.parent;
    }
    return false;
}

fn runDefaultAction(document: *dom.Document, event: *KeyEvent, scope: ?*dom.Node) bool {
    const target = event.target orelse return false;
    if (!isConnected(document, target)) return false;
    if (!event.mods.ctrl and !event.mods.alt) {
        if ((target.isCheckbox() and !target.isDisabled()) or target.isSummary()) {
            const space = switch (event.key) {
                .enter => target.isSummary(),
                .char => |ch| ch == ' ',
                .text => |text| std.mem.eql(u8, text, " "),
                else => false,
            };
            if (space) {
                var click = MouseEvent{ .kind = .click, .button = .left };
                dispatchWindowMouse(document, target, &click);
                return true;
            }
        }
    }
    if (runControlDefaults(document, event, scope)) return true;
    if (event.mods.ctrl or event.mods.alt) return false;
    const direction: FocusDirection = switch (event.key) {
        .tab => if (event.mods.shift) .backward else .forward,
        .backtab => .backward,
        else => return false,
    };
    return if (scope) |root| moveFocusWithin(document, root, direction) else moveFocus(document, direction);
}

fn dispatchMousePath(document: *dom.Document, target: *dom.Node, event: *MouseEvent, lifetime: dom.Document.Generation) void {
    if (!event.propagation_stopped) invokeMouseListenerEntries(&document.window_listeners, event, true);
    if (!lifetime.isCurrent()) return;
    if (!event.propagation_stopped) invokeMouseListenerEntries(&document.document_listeners, event, true);
    if (!lifetime.isCurrent()) return;
    if (document.active_capture_listeners != 0) {
        dispatchMouseCapture(target, event, lifetime);
        if (!lifetime.isCurrent()) return;
    }
    if (!event.propagation_stopped) dispatchMouseAtTarget(target, event);
    if (!lifetime.isCurrent()) return;
    if (event.boundary == .enter or event.boundary == .leave) return;
    if (!event.propagation_stopped) dispatchMouseBubble(target, event, lifetime);
    if (!lifetime.isCurrent()) return;
    if (!event.propagation_stopped) invokeMouseListenerEntries(&document.document_listeners, event, false);
    if (!lifetime.isCurrent()) return;
    if (!event.propagation_stopped) invokeMouseListenerEntries(&document.window_listeners, event, false);
    if (!lifetime.isCurrent()) return;
}

fn fireBoundary(document: *dom.Document, target: *dom.Node, related: ?*dom.Node, kind: MouseBoundary, sample: *const MouseEvent) void {
    var event = MouseEvent{
        .kind = .move,
        .boundary = kind,
        .is_trusted = sample.is_trusted,
        .target = target,
        .related_target = related,
        .document = document,
        .x = sample.x,
        .y = sample.y,
        .mods = sample.mods,
        .button = sample.button,
    };
    dispatchMousePath(document, target, &event, document.currentGeneration());
}

fn capturesBoundary(entries: []const ListenerEntry) bool {
    for (entries) |entry| {
        if (!entry.removed and entry.listener.capture and
            (entry.listener.mouse_leave != null or entry.listener.mouse_enter != null)) return true;
    }
    return false;
}

/// Snapshot both chains before the first callback. A listener can replace
/// either subtree or clear the document while the pointer is crossing it.
pub fn updateMouseTarget(document: *dom.Document, next: ?*dom.Node, sample: *const MouseEvent) void {
    const previous = document.hoverTarget();
    if (!document.setHoverTarget(next)) return;
    const lifetime = document.currentGeneration();
    const shared = if (previous != null and next != null) commonInclusiveAncestor(previous.?, next.?) else null;
    var storage: [max_stack_ancestors]*dom.Node = undefined;
    var count: usize = 0;
    for ([_]?*dom.Node{ previous, next }) |target| {
        var cur = target;
        while (cur != shared) : (cur = cur.?.parent) count += 1;
    }
    const nodes = if (count <= storage.len) storage[0..count] else document.allocator.alloc(*dom.Node, count) catch return;
    defer if (count > storage.len) document.allocator.free(nodes);
    var len: usize = 0;
    var split: usize = 0;
    for ([_]?*dom.Node{ previous, next }, 0..) |target, index| {
        var cur = target;
        while (cur != shared) : (cur = cur.?.parent) {
            nodes[len] = cur.?.retain();
            len += 1;
        }
        if (index == 0) split = len;
    }
    if (shared) |node| _ = node.retain();
    defer if (lifetime.isCurrent()) {
        for (nodes) |node| node.release();
        if (shared) |node| node.release();
    };
    const capture = document.active_capture_listeners != 0 or capturesBoundary(document.document_listeners.items) or
        capturesBoundary(document.window_listeners.items);
    if (previous) |node| fireBoundary(document, node, next, .out, sample);
    if (!lifetime.isCurrent()) return;
    for (nodes[0..split]) |node| {
        if (node.bits.has_listeners or capture)
            fireBoundary(document, node, next, .leave, sample);
        if (!lifetime.isCurrent()) return;
    }
    if (next) |node| {
        if (document.hoverTarget() != node) return;
        fireBoundary(document, node, previous, .over, sample);
        while (len > split) {
            if (!lifetime.isCurrent() or document.hoverTarget() != node) return;
            len -= 1;
            const entered = nodes[len];
            if ((entered.bits.has_listeners or capture) and entered.contains(node))
                fireBoundary(document, entered, previous, .enter, sample);
        }
    }
}

/// Dispatches a mouse event at `target`, the element hit-tested for the cell.
/// The propagation flags are reset before the dispatch. A non-canceled press
/// focuses the nearest focusable ancestor (or blurs), as TermDOM and browsers
/// do. A primary click activates a checkbox. Motion additionally
/// records `target` as the document's hover target; `Element.hover_style` is
/// applied by the painter.
pub fn dispatchMouse(document: *dom.Document, target: *dom.Node, event: *MouseEvent) void {
    dispatchMouseImpl(document, target, event, false);
}

pub fn dispatchWindowMouse(document: *dom.Document, target: *dom.Node, event: *MouseEvent) void {
    dispatchMouseImpl(document, target, event, true);
}

fn dispatchMouseImpl(document: *dom.Document, target: *dom.Node, event: *MouseEvent, trusted: bool) void {
    event.is_trusted = trusted;
    const lifetime = target.ownerDocument().currentGeneration();
    _ = target.retain();
    defer if (lifetime.isCurrent()) target.release();
    defer {
        event.current_target = null;
        if (!lifetime.isCurrent() or !isConnected(document, target)) event.target = null;
    }
    event.target = target;
    event.document = document;
    event.current_target = null;
    event.phase = .target;
    event.default_prevented = false;
    event.propagation_stopped = false;
    event.immediate_stopped = false;

    if (event.kind == .move) {
        updateMouseTarget(document, target, event);
        if (!lifetime.isCurrent() or document.hoverTarget() != target) return;
    }

    if (document.text_selection.beforeMouse(target, event)) return;

    // Checkbox click listeners see the tentative value. Canceling the click
    // restores it; a successful activation clears indeterminate and sends
    // input followed by change, matching HTML's checkbox activation steps.
    const checkbox = if (event.kind == .click and event.button == .left and target.isCheckbox()) target else null;
    const previous = if (checkbox) |input| input.isChecked() else false;
    const previous_indeterminate = if (checkbox) |input| input.isIndeterminate() else false;
    if (checkbox) |input| {
        if (input.isDisabled()) return;
        input.setIndeterminate(false);
        input.setChecked(!previous);
    }
    dispatchMousePath(document, target, event, lifetime);
    if (!lifetime.isCurrent()) return;
    if (checkbox) |input| {
        if (input.isCheckbox()) {
            if (event.default_prevented) {
                input.setChecked(previous);
                input.setIndeterminate(previous_indeterminate);
            } else if (input.isChecked() != previous or input.isIndeterminate() != previous_indeterminate) {
                dispatchInputChange(input);
            }
        }
    } else if (!event.default_prevented) {
        if (event.kind == .click and event.button == .left) {
            var current: ?*dom.Node = target;
            while (current) |node| : (current = node.parent) {
                if (node.isTag(.a) or node.isTag(.button) or node.isTag(.input)) break;
                if (!node.isSummary() or !node.isFocusableFlag()) continue;
                const details = node.parent.?;
                if (details.getAttribute("open") != null) details.removeAttribute("open") else details.setAttribute("open", "") catch return;
                // The terminal dispatches the toggle after the default action,
                // without the browser's deferred toggle task queue.
                if (document.text_selection.scope) |scope| {
                    if (commonInclusiveAncestor(scope, details) == scope) document.text_selection.clear();
                }
                dispatchUiEvent(details, .toggle);
                if (!lifetime.isCurrent()) return;
                break;
            }
        }
        // Complete the press focus action first: a non-focusable text
        // element may use its enclosing focusable container.
        runMouseDefaultAction(document, event);
        if (lifetime.isCurrent() and isConnected(document, target)) document.text_selection.mouseDown(target, event);
    }

    // UI Events: a double click is its own event, after the click and after
    // the click's default action. `dblclick` listeners on selected text still
    // run; the selection itself was already applied on the press.
    if (event.kind == .click and event.button == .left and
        event.detail >= 2 and event.detail % 2 == 0 and
        lifetime.isCurrent() and isConnected(document, target))
    {
        var dbl = MouseEvent{
            .kind = .dblclick,
            .x = event.x,
            .y = event.y,
            .button = event.button,
            .mods = event.mods,
            .detail = event.detail,
            .delta_x = event.delta_x,
            .delta_y = event.delta_y,
        };
        dispatchMouseImpl(document, target, &dbl, trusted);
    }
}

fn dispatchMouseCapture(target: *dom.Node, event: *MouseEvent, lifetime: dom.Document.Generation) void {
    var ancestors: [max_stack_ancestors]*dom.Node = undefined;
    var count: usize = 0;
    var any_listeners = false;
    var cur = target.parent;
    while (cur) |node| : (cur = node.parent) {
        if (count == max_stack_ancestors) {
            dispatchMouseCaptureRecursive(target, event, lifetime);
            return;
        }
        ancestors[count] = node;
        count += 1;
        if (node.bits.has_listeners) any_listeners = true;
    }
    if (!any_listeners) return;
    for (ancestors[0..count]) |node| _ = node.retain();
    defer if (lifetime.isCurrent()) {
        for (ancestors[0..count]) |node| node.release();
    };
    var i = count;
    while (i > 0) {
        i -= 1;
        if (!lifetime.isCurrent() or event.propagation_stopped) return;
        const node = ancestors[i];
        if (!node.bits.has_listeners) continue;
        event.current_target = node;
        event.phase = .capture;
        invokeMouseListeners(node, event, true);
    }
}

fn dispatchMouseCaptureRecursive(node: *dom.Node, event: *MouseEvent, lifetime: dom.Document.Generation) void {
    _ = node.retain();
    defer if (lifetime.isCurrent()) node.release();
    if (node.parent) |parent| {
        dispatchMouseCaptureRecursive(parent, event, lifetime);
        if (!lifetime.isCurrent()) return;
        if (event.propagation_stopped) return;
    }
    if (node == event.target or !node.bits.has_listeners) return;
    event.current_target = node;
    event.phase = .capture;
    invokeMouseListeners(node, event, true);
}

fn dispatchMouseAtTarget(target: *dom.Node, event: *MouseEvent) void {
    if (!target.bits.has_listeners) return;
    const rare = target.rareData() orelse return;
    if (rare.listeners.items.len == 0) return;
    event.current_target = target;
    event.phase = .target;
    var listeners = ListenerIterator.fromRare(target, rare);
    while (listeners.next()) |listener| {
        if (event.immediate_stopped) return;
        invokeMouseListener(listener, event);
    }
}

fn dispatchMouseBubble(target: *dom.Node, event: *MouseEvent, lifetime: dom.Document.Generation) void {
    var current = target.parent;
    while (current) |node| {
        if (event.propagation_stopped) return;
        if (!node.bits.has_listeners) {
            current = node.parent;
            continue;
        }
        const rare = node.rareData() orelse {
            current = node.parent;
            continue;
        };
        if (rare.listeners.items.len == 0) {
            current = node.parent;
            continue;
        }
        event.current_target = node;
        event.phase = .bubble;
        _ = node.retain();
        invokeMouseListenersRare(node, rare, event, false);
        if (!lifetime.isCurrent()) return;
        current = node.parent;
        node.release();
    }
}

fn invokeMouseListeners(node: *dom.Node, event: *MouseEvent, capture: bool) void {
    const rare = node.rareData() orelse return;
    invokeMouseListenersRare(node, rare, event, capture);
}

fn invokeMouseListenersRare(node: *dom.Node, rare: *const dom.NodeRareData, event: *MouseEvent, capture: bool) void {
    if (rare.listeners.items.len == 0) return;
    var listeners = ListenerIterator.fromRare(node, rare);
    while (listeners.next()) |listener| {
        if (event.immediate_stopped) return;
        if (listener.capture != capture) continue;
        invokeMouseListener(listener, event);
    }
}

fn invokeMouseListener(listener: Listener, event: *MouseEvent) void {
    const handler = (if (event.boundary) |kind| switch (kind) {
        .out => listener.mouse_out,
        .leave => listener.mouse_leave,
        .over => listener.mouse_over,
        .enter => listener.mouse_enter,
    } else switch (event.kind) {
        .down => listener.mouse_down,
        .move => listener.mouse_move,
        .up => listener.mouse_up,
        .cancel => listener.pointer_cancel,
        .click => listener.click,
        .dblclick => listener.dblclick,
        .wheel => listener.wheel,
    }) orelse return;
    handler(listener.context, event);
}

fn invokeMouseListenerEntries(entries: *const std.ArrayList(ListenerEntry), event: *MouseEvent, capture: bool) void {
    // Document and Window do not have a Node identity.
    event.current_target = null;
    event.phase = if (capture) .capture else .bubble;
    const end = entries.items.len;
    var index: usize = 0;
    while (index < end and index < entries.items.len) : (index += 1) {
        const entry = entries.items[index];
        if (entry.removed) continue;
        if (entry.listener.capture != capture) continue;
        if (event.immediate_stopped) return;
        invokeMouseListener(entry.listener, event);
    }
}

fn runMouseDefaultAction(document: *dom.Document, event: *MouseEvent) void {
    if (event.kind != .down) return;
    const lifetime = document.currentGeneration();
    if (focusableAncestor(document, event.target)) |node| {
        _ = node.retain();
        defer if (lifetime.isCurrent()) node.release();
        _ = focus(document, node);
        if (!lifetime.isCurrent() or !isConnected(document, node)) return;
        // The next Tab starts at the element that was pressed, matching the
        // browser's sequential focus navigation starting point.
        document.focus_start = node;
    } else {
        if (document.active_element != null) blur(document);
        // A press on non-focusable content still sets the starting point; Tab
        // then continues in tree order from that position instead of restarting.
        if (lifetime.isCurrent()) {
            if (event.target) |node| {
                if (isConnected(document, node)) document.focus_start = node;
            }
        }
    }
}

/// The nearest inclusive ancestor that can take focus, or null. A press on
/// text or other non-focusable content blurs, as in a browser.
fn focusableAncestor(document: *const dom.Document, target: ?*dom.Node) ?*dom.Node {
    var current = target;
    while (current) |node| : (current = node.parent) {
        if (canFocus(document, node)) return node;
    }
    return null;
}

/// The nearest common ancestor of two connected nodes, used to pick the click
/// target when a press and its release landed on different elements.
pub fn commonInclusiveAncestor(a: *dom.Node, b: *dom.Node) ?*dom.Node {
    if (a == b) return a;
    if (a.parent == b.parent) return a.parent;
    var depth_a: usize = 0;
    var cur_a: ?*dom.Node = a;
    while (cur_a) |node| : (cur_a = node.parent) depth_a += 1;
    var depth_b: usize = 0;
    var cur_b: ?*dom.Node = b;
    while (cur_b) |node| : (cur_b = node.parent) depth_b += 1;

    var pa: ?*dom.Node = a;
    var pb: ?*dom.Node = b;
    while (depth_a > depth_b) : (depth_a -= 1) pa = pa.?.parent;
    while (depth_b > depth_a) : (depth_b -= 1) pb = pb.?.parent;
    while (pa != null and pb != null) {
        if (pa == pb) return pa;
        pa = pa.?.parent;
        pb = pb.?.parent;
    }
    return null;
}

/// The focused element, or the root when nothing is focused. Browsers return
/// the body in the same situation; our root viewport is that fallback.
pub fn activeElement(document: *const dom.Document) ?*dom.Node {
    return document.active_element orelse document.root;
}

/// Moves focus to `node`. Only connected, rendered, `focusable` elements take
/// focus. An already focused node is a no-op.
///
/// This follows the browser focus-update sequence: focus is cleared before the
/// old element's blur/focusout, and the move is abandoned when a blur, focusout
/// or focus handler retargets focus. That keeps `activeElement` and the events
/// observers see consistent with the final focused element.
pub fn focus(document: *dom.Document, node: *dom.Node) bool {
    const lifetime = node.ownerDocument().currentGeneration();
    _ = node.retain();
    defer if (lifetime.isCurrent()) node.release();
    if (document.active_element == node) return true;
    if (!canFocus(document, node)) return false;

    const previous = document.active_element;
    if (previous) |old| _ = old.retain();
    defer if (lifetime.isCurrent()) {
        if (previous) |old| old.release();
    };
    // The browser's activeElement is the body (our root fallback) while blur
    // and focusout run; the next focused element is only installed afterwards.
    document.active_element = null;
    var ran_blur_handler = false;
    if (previous) |old| {
        if (dispatchFocusEvent(old, .blur, .{ .related_target = node })) ran_blur_handler = true;
        if (!lifetime.isCurrent()) return false;
        if (dispatchFocusEvent(old, .focus_out, .{ .related_target = node })) ran_blur_handler = true;
        if (!lifetime.isCurrent()) return false;
        // A handler moved focus (or already installed the requested node);
        // the outer call must not dispatch focus/focusin again.
        if (document.active_element != null) return document.active_element == node;
    }

    if (ran_blur_handler and !canFocus(document, node)) return false;
    document.active_element = node;
    document.text_selection.focusChanged(node);
    _ = dispatchFocusEvent(node, .focus, .{ .related_target = previous });
    if (!lifetime.isCurrent()) return false;
    // focusin is delivered only while the node still owns focus. A focus
    // handler may blur it or move focus elsewhere.
    if (document.active_element != node) return false;
    _ = dispatchFocusEvent(node, .focus_in, .{ .related_target = previous });
    return document.active_element == node;
}

/// Clears focus from the active element, if any.
pub fn blur(document: *dom.Document) void {
    const previous = document.active_element orelse return;
    const lifetime = previous.ownerDocument().currentGeneration();
    _ = previous.retain();
    defer if (lifetime.isCurrent()) previous.release();

    document.active_element = null;
    _ = dispatchFocusEvent(previous, .blur, .{});
    if (!lifetime.isCurrent()) return;
    _ = dispatchFocusEvent(previous, .focus_out, .{});
}

/// Clears focus when the active element is inside a subtree that is about to
/// be removed. Like the references, no blur fires for an element that is
/// already leaving the tree. The sequential focus starting point is dropped too
/// when it pointed into the removed subtree.
pub fn clearFocusWithin(document: *dom.Document, subtree: *dom.Node) void {
    if (document.active_element) |active| {
        if (isInclusiveAncestor(subtree, active)) {
            document.clearTextCursor(active);
            document.active_element = null;
        }
    }
    if (document.focus_start) |start| {
        if (isInclusiveAncestor(subtree, start)) document.focus_start = null;
    }
}

/// Clears focus after the root changed, when the active element is no longer
/// connected to the new tree. A stale sequential focus starting point is
/// dropped the same way.
pub fn clearDetachedFocus(document: *dom.Document) void {
    if (document.active_element) |active| {
        if (!isConnected(document, active)) {
            document.clearTextCursor(active);
            document.active_element = null;
        }
    }
    if (document.focus_start) |start| {
        if (!isConnected(document, start)) document.focus_start = null;
    }
}

/// A focusable area: connected, `focusable`, rendered, and visible. A negative
/// `tab_index` stays programmatically focusable but is skipped by Tab.
pub fn canFocus(document: *const dom.Document, node: *const dom.Node) bool {
    if (!node.isElement()) return false;
    if (!node.isFocusableFlag() or (node.isCheckbox() and node.isDisabled())) return false;
    if (node.isTag(.summary) and !node.isSummary()) return false;
    const root = document.root orelse return false;

    var visibility: ?style_mod.Visibility = null;
    var connected = false;
    var current: ?*const dom.Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate.hiddenByDisclosure()) return false;
        if (candidate == root) connected = true;
        if (candidate.isElement()) {
            const classes = candidate.classList();
            if (css.resolveDisplayFrom(
                &document.class_styles,
                classes,
                candidate.inlineDisplay(),
                dom.defaultDisplay(candidate.tag()),
            ) == .none) return false;
            if (visibility == null) {
                visibility = css.resolveOwnVisibilityFrom(
                    &document.class_styles,
                    classes,
                    candidate.inlineVisibility(),
                );
            }
        }
    }
    if (!connected) return false;
    return (visibility orelse .visible) == .visible;
}

/// Moves focus to the next/previous tab stop. Positive `tab_index` values come
/// first in ascending order, then `tab_index == 0` in tree order, tying on tree
/// order within a group. Negative values are focusable but not tab stops.
///
/// When the current element (or the last pressed element) is not itself a tab
/// stop, the HTML algorithm switches to DOM order and picks the nearest tab
/// stop after/before it in tree order. Navigation wraps around.
pub fn moveFocus(document: *dom.Document, direction: FocusDirection) bool {
    return moveFocusInScope(document, document.root orelse return false, direction, true, true);
}

/// Search only the native container's own focus stops, without wrapping at
/// its boundary. A caller can then advance focus to the adjacent container.
pub fn moveFocusWithin(document: *dom.Document, root: *dom.Node, direction: FocusDirection) bool {
    if (!isConnected(document, root)) return false;
    return moveFocusInScope(document, root, direction, false, true);
}

pub fn focusScopeEdge(document: *dom.Document, root: *dom.Node, direction: FocusDirection) bool {
    if (!isConnected(document, root)) return false;
    return moveFocusInScope(document, root, direction, false, false);
}

fn moveFocusInScope(document: *dom.Document, root: *dom.Node, direction: FocusDirection, wrap: bool, use_start: bool) bool {
    // Check ancestors above `root` once for `display: none`, closed disclosure,
    // and inherited `visibility`, so traversal never re-walks above `root`.
    var initial_visibility: style_mod.Visibility = .visible;
    var ancestor = root.parent;
    var visibility_resolved = false;
    while (ancestor) |candidate| : (ancestor = candidate.parent) {
        if (candidate.hiddenByDisclosure()) return false;
        if (candidate.isElement()) {
            const classes = candidate.classList();
            if (css.resolveDisplayFrom(
                &document.class_styles,
                classes,
                candidate.inlineDisplay(),
                dom.defaultDisplay(candidate.tag()),
            ) == .none) return false;
            if (!visibility_resolved) {
                if (css.resolveOwnVisibilityFrom(
                    &document.class_styles,
                    classes,
                    candidate.inlineVisibility(),
                )) |vis| {
                    initial_visibility = vis;
                    visibility_resolved = true;
                }
            }
        }
    }

    const current = document.active_element;
    const start_node = if (use_start) current orelse document.focus_start else null;
    const start_info = resolveStartInfo(document, root, start_node, initial_visibility);

    // Fast path: when starting from a `tab_index == 0` stop or a non-stop
    // inside `root` (and within stack depth), step directly in tree order
    // without scanning the entire DOM.
    if (start_info) |info| {
        if (!info.is_stop or info.tab_index == 0) {
            if (info.depth <= max_stack_ancestors) {
                switch (stepFocusLocal(document, root, info, direction, current, initial_visibility)) {
                    .found => |target| {
                        if (target == current) return true;
                        const moved = focus(document, target);
                        if (moved) document.focus_start = null;
                        return moved;
                    },
                    .reached_end => {
                        if (!wrap) return false;
                        // Wrap to the first/last stop in scope via single-pass edge search.
                        var edge_search = FocusSearch{
                            .document = document,
                            .forward = direction == .forward,
                            .active = current,
                            .start = null,
                            .wrap = true,
                        };
                        edge_search.walk(root, false, initial_visibility, false);
                        const target = edge_search.target() orelse return false;
                        if (target == current) return true;
                        const moved = focus(document, target);
                        if (moved) document.focus_start = null;
                        return moved;
                    },
                    .fallback => {},
                }
            }
        }
    }

    var search = FocusSearch{
        .document = document,
        .forward = direction == .forward,
        .active = current,
        .start = start_info,
        .wrap = wrap,
    };
    search.walk(root, false, initial_visibility, false);

    const target = search.target() orelse return false;
    if (target == current) return true;
    const moved = focus(document, target);
    if (moved) document.focus_start = null;
    return moved;
}

const FocusStop = struct {
    tab_index: i32,
    order: usize,
};

/// The focused/starting element resolved once in O(depth). `is_stop` is false
/// for a negative tabindex, non-focusable or hidden element; Tab then selects
/// in DOM order instead of tabindex order.
const FocusStart = struct {
    node: *dom.Node,
    tab_index: i32,
    is_stop: bool,
    hidden: bool,
    depth: usize,
};

const FocusFrame = struct {
    node: *dom.Node,
    visibility: style_mod.Visibility,
    hidden: bool,
    closed_details: bool,
};

const LocalStepResult = union(enum) {
    found: *dom.Node,
    reached_end,
    fallback,
};

inline fn isClosedDetails(node: *const dom.Node) bool {
    return node.isTag(.details) and node.getAttribute("open") == null;
}

inline fn isNodeValidFocusStop(node: *const dom.Node, visibility: style_mod.Visibility, hidden: bool) bool {
    if (hidden or visibility != .visible) return false;
    if (!node.isFocusableFlag()) return false;
    if (node.tag() == .summary and !node.isSummary()) return false;
    if (node.isCheckbox() and node.isDisabled()) return false;
    return true;
}

fn makeFocusFrame(document: *const dom.Document, node: *dom.Node, parent_hidden: bool, parent_visibility: style_mod.Visibility, parent_closed_details: bool) FocusFrame {
    var hidden = parent_hidden or (parent_closed_details and !node.isSummary());
    var visibility = parent_visibility;
    if (!hidden and node.isElement()) {
        const classes = node.classList();
        if (css.resolveDisplayFrom(
            &document.class_styles,
            classes,
            node.inlineDisplay(),
            dom.defaultDisplay(node.tag()),
        ) == .none) {
            hidden = true;
        } else if (css.resolveOwnVisibilityFrom(
            &document.class_styles,
            classes,
            node.inlineVisibility(),
        )) |own_vis| {
            visibility = own_vis;
        }
    }
    return .{
        .node = node,
        .visibility = visibility,
        .hidden = hidden,
        .closed_details = !hidden and isClosedDetails(node),
    };
}

fn resolveStartInfo(
    document: *const dom.Document,
    root: *dom.Node,
    target: ?*dom.Node,
    initial_visibility: style_mod.Visibility,
) ?FocusStart {
    const wanted = target orelse return null;
    if (!wanted.isElement()) return null;

    // Walk up from `wanted` to `root` once to verify containment and compute
    // hidden/visibility state without scanning the whole tree.
    var depth: usize = 0;
    var hidden = false;
    var visibility: ?style_mod.Visibility = null;
    var found_root = false;
    var cur: ?*dom.Node = wanted;
    while (cur) |node| : (cur = node.parent) {
        depth += 1;
        if (node.hiddenByDisclosure()) hidden = true;
        if (node.isElement()) {
            const classes = node.classList();
            if (!hidden and css.resolveDisplayFrom(
                &document.class_styles,
                classes,
                node.inlineDisplay(),
                dom.defaultDisplay(node.tag()),
            ) == .none) {
                hidden = true;
            }
            if (visibility == null) {
                visibility = css.resolveOwnVisibilityFrom(
                    &document.class_styles,
                    classes,
                    node.inlineVisibility(),
                );
            }
        }
        if (node == root) {
            found_root = true;
            break;
        }
    }
    if (!found_root) return null;

    const tab_idx = wanted.tabIndex();
    const resolved_vis = visibility orelse initial_visibility;
    return .{
        .node = wanted,
        .tab_index = tab_idx,
        .is_stop = tab_idx >= 0 and isNodeValidFocusStop(wanted, resolved_vis, hidden),
        .hidden = hidden,
        .depth = depth,
    };
}

inline fn firstElementChild(node: *const dom.Node) ?*dom.Node {
    var child = node.firstChild();
    while (child) |c| : (child = c.next) {
        if (c.isElement()) return c;
    }
    return null;
}

inline fn lastElementChild(node: *const dom.Node) ?*dom.Node {
    var child = node.lastChild();
    while (child) |c| : (child = c.previousSibling()) {
        if (c.isElement()) return c;
    }
    return null;
}

inline fn nextElementSibling(node: *const dom.Node) ?*dom.Node {
    var cur = node.next;
    while (cur) |c| : (cur = c.next) {
        if (c.isElement()) return c;
    }
    return null;
}

inline fn prevElementSibling(node: *const dom.Node) ?*dom.Node {
    var cur = node.previousSibling();
    while (cur) |c| : (cur = c.previousSibling()) {
        if (c.isElement()) return c;
    }
    return null;
}

fn stepFocusLocal(
    document: *const dom.Document,
    root: *dom.Node,
    start: FocusStart,
    direction: FocusDirection,
    active: ?*dom.Node,
    initial_visibility: style_mod.Visibility,
) LocalStepResult {
    // Reconstruct path root -> ... -> start.node on a small stack.
    var raw_path: [max_stack_ancestors]*dom.Node = undefined;
    var count: usize = 0;
    var cur: ?*dom.Node = start.node;
    while (cur) |node| : (cur = node.parent) {
        if (count == max_stack_ancestors) return .fallback;
        raw_path[count] = node;
        count += 1;
        if (node == root) break;
    }

    var stack: [max_stack_ancestors]FocusFrame = undefined;
    var sp: usize = 0;
    var i = count;
    while (i > 0) {
        i -= 1;
        const node = raw_path[i];
        const frame = if (sp == 0)
            makeFocusFrame(document, node, node.hiddenByDisclosure(), initial_visibility, false)
        else
            makeFocusFrame(document, node, stack[sp - 1].hidden, stack[sp - 1].visibility, stack[sp - 1].closed_details);
        stack[sp] = frame;
        sp += 1;
    }

    const require_zero = start.is_stop;
    const skip_node = if (start.is_stop) active else start.node;

    if (direction == .forward) {
        while (true) {
            const top = stack[sp - 1];
            // Descend into children only if the current subtree is not hidden.
            var pushed_child = false;
            if (!top.hidden) {
                if (firstElementChild(top.node)) |child| {
                    if (sp == max_stack_ancestors) return .fallback;
                    stack[sp] = makeFocusFrame(document, child, top.hidden, top.visibility, top.closed_details);
                    sp += 1;
                    pushed_child = true;
                }
            }
            if (!pushed_child) {
                var advanced = false;
                while (sp > 1) {
                    const leaving = stack[sp - 1].node;
                    sp -= 1;
                    if (nextElementSibling(leaving)) |sibling| {
                        const parent = stack[sp - 1];
                        stack[sp] = makeFocusFrame(document, sibling, parent.hidden, parent.visibility, parent.closed_details);
                        sp += 1;
                        advanced = true;
                        break;
                    }
                }
                if (!advanced) return .reached_end;
            }

            const candidate = stack[sp - 1];
            if (candidate.node != skip_node and isNodeValidFocusStop(candidate.node, candidate.visibility, candidate.hidden)) {
                const tab_idx = candidate.node.tabIndex();
                if (if (require_zero) tab_idx == 0 else tab_idx >= 0) {
                    return .{ .found = candidate.node };
                }
            }
        }
    } else {
        while (true) {
            if (sp <= 1) {
                // Backward from a tab_index == 0 stop may still need to jump to
                // the highest positive tab_index anywhere later in the scope.
                return if (start.is_stop) .fallback else .reached_end;
            }
            const leaving = stack[sp - 1].node;
            sp -= 1;
            const parent = stack[sp - 1];

            if (prevElementSibling(leaving)) |prev| {
                if (sp == max_stack_ancestors) return .fallback;
                var frame = makeFocusFrame(document, prev, parent.hidden, parent.visibility, parent.closed_details);
                stack[sp] = frame;
                sp += 1;
                while (!frame.hidden) {
                    const last = lastElementChild(frame.node) orelse break;
                    if (sp == max_stack_ancestors) return .fallback;
                    frame = makeFocusFrame(document, last, frame.hidden, frame.visibility, frame.closed_details);
                    stack[sp] = frame;
                    sp += 1;
                }
            }

            const candidate = stack[sp - 1];
            if (candidate.node != skip_node and isNodeValidFocusStop(candidate.node, candidate.visibility, candidate.hidden)) {
                const tab_idx = candidate.node.tabIndex();
                if (if (require_zero) tab_idx == 0 else tab_idx >= 0) {
                    return .{ .found = candidate.node };
                }
            }
        }
    }
}

const FocusSearch = struct {
    document: *dom.Document,
    forward: bool,
    active: ?*dom.Node,
    start: ?FocusStart = null,
    wrap: bool = true,
    seen_start: bool = false,
    order: usize = 0,
    edge: ?*dom.Node = null,
    edge_stop: FocusStop = .{ .tab_index = 0, .order = 0 },
    chosen: ?*dom.Node = null,
    chosen_stop: FocusStop = .{ .tab_index = 0, .order = 0 },
    dom_chosen: ?*dom.Node = null,
    dom_chosen_order: usize = 0,

    fn walk(self: *FocusSearch, node: *dom.Node, inherited_hidden: bool, inherited_visibility: style_mod.Visibility, parent_closed_details: bool) void {
        var hidden = inherited_hidden or (if (parent_closed_details) !node.isSummary() else node.hiddenByDisclosure());
        var visibility = inherited_visibility;
        if (node.isElement()) {
            const is_start = if (self.start) |s| node == s.node else false;
            if (is_start) self.seen_start = true;

            const current_order = self.order;
            self.order += 1;
            if (!hidden) {
                const classes = node.classList();
                if (css.resolveDisplayFrom(
                    &self.document.class_styles,
                    classes,
                    node.inlineDisplay(),
                    dom.defaultDisplay(node.tag()),
                ) == .none) {
                    hidden = true;
                } else {
                    if (css.resolveOwnVisibilityFrom(
                        &self.document.class_styles,
                        classes,
                        node.inlineVisibility(),
                    )) |own_vis| {
                        visibility = own_vis;
                    }
                    if (isNodeValidFocusStop(node, visibility, false)) {
                        const tab_idx = node.tabIndex();
                        if (tab_idx >= 0) {
                            self.consider(node, tab_idx, current_order, is_start);
                        }
                    }
                }
            }
        }

        // Skip descending into hidden subtrees unless `start.node` itself is
        // hidden and has not yet been passed in pre-order.
        if (hidden) {
            const need_start = if (self.start) |s| s.hidden and !self.seen_start else false;
            if (!need_start) return;
        }

        const closed_details = !hidden and isClosedDetails(node);
        var child = node.firstChild();
        while (child) |current| : (child = current.next) {
            if (current.isElement()) self.walk(current, hidden, visibility, closed_details);
        }
    }

    fn consider(self: *FocusSearch, node: *dom.Node, tab_index: i32, order: usize, is_start: bool) void {
        const stop = FocusStop{ .tab_index = tab_index, .order = order };
        if (self.edge == null or self.beforeEdge(stop)) {
            self.edge = node;
            self.edge_stop = stop;
        }

        const start = self.start orelse return;
        if (start.is_stop) {
            if (node == self.active or is_start) return;
            if (self.pastStart(tab_index, start.tab_index)) {
                if (self.chosen == null or self.beforeChosen(stop)) {
                    self.chosen = node;
                    self.chosen_stop = stop;
                }
            }
        } else {
            if (is_start) return;
            const after = if (self.forward) self.seen_start else !self.seen_start;
            if (!after) return;
            if (self.beforeDomChosen(order)) {
                self.dom_chosen = node;
                self.dom_chosen_order = order;
            }
        }
    }

    fn pastStart(self: *const FocusSearch, candidate_tab: i32, start_tab: i32) bool {
        const c_pos = candidate_tab > 0;
        const s_pos = start_tab > 0;
        const candidate_before_start = if (c_pos != s_pos)
            c_pos
        else if (c_pos and candidate_tab != start_tab)
            candidate_tab < start_tab
        else
            !self.seen_start;
        return if (self.forward) !candidate_before_start else candidate_before_start;
    }

    fn target(self: *const FocusSearch) ?*dom.Node {
        const start = self.start orelse return self.edge;
        const chosen = if (start.is_stop) self.chosen else self.dom_chosen;
        return chosen orelse if (self.wrap) self.edge else null;
    }

    fn beforeEdge(self: *const FocusSearch, candidate: FocusStop) bool {
        if (self.forward) {
            return focusOrderBefore(candidate, self.edge_stop);
        }
        return focusOrderBefore(self.edge_stop, candidate);
    }

    fn beforeChosen(self: *const FocusSearch, candidate: FocusStop) bool {
        if (self.forward) {
            return focusOrderBefore(candidate, self.chosen_stop);
        }
        return focusOrderBefore(self.chosen_stop, candidate);
    }

    fn beforeDomChosen(self: *const FocusSearch, order: usize) bool {
        if (self.dom_chosen == null) return true;
        return if (self.forward) order < self.dom_chosen_order else order > self.dom_chosen_order;
    }
};

/// Sequential focus navigation order: positive tabindex first (ascending),
/// then tabindex 0, ties broken by tree order.
fn focusOrderBefore(a: FocusStop, b: FocusStop) bool {
    const a_positive = a.tab_index > 0;
    const b_positive = b.tab_index > 0;

    if (a_positive != b_positive) return a_positive;
    if (a_positive and a.tab_index != b.tab_index) return a.tab_index < b.tab_index;
    return a.order < b.order;
}

const FocusKind = enum { focus, blur, focus_in, focus_out };

const FocusEventOptions = struct {
    related_target: ?*dom.Node = null,
};

fn invokeFocusListenerEntries(entries: *const std.ArrayList(ListenerEntry), kind: FocusKind, event: *FocusEvent, phase: Phase, capture: bool) bool {
    var ran = false;
    const end = entries.items.len;
    var index: usize = 0;
    while (index < end and index < entries.items.len) : (index += 1) {
        const entry = entries.items[index];
        if (entry.removed) continue;
        if (entry.listener.capture != capture) continue;
        if (event.immediate_stopped) return ran;
        const handler = switch (kind) {
            .focus => entry.listener.focus,
            .blur => entry.listener.blur,
            .focus_in => entry.listener.focus_in,
            .focus_out => entry.listener.focus_out,
        } orelse continue;
        event.phase = phase;
        ran = true;
        handler(entry.listener.context, event);
    }
    return ran;
}

fn dispatchFocusEvent(target: *dom.Node, kind: FocusKind, options: FocusEventOptions) bool {
    const document = target.ownerDocument();
    const lifetime = document.currentGeneration();
    _ = target.retain();
    defer if (lifetime.isCurrent()) target.release();
    var event = FocusEvent{
        .target = target,
        .document = document,
        .related_target = options.related_target,
    };

    event.current_target = target;
    event.phase = .target;
    var ran = invokeFocusListenerEntries(&document.window_listeners, kind, &event, .capture, true);
    if (!lifetime.isCurrent()) return ran;
    if (!event.propagation_stopped) {
        if (invokeFocusListenerEntries(&document.document_listeners, kind, &event, .capture, true)) ran = true;
    }
    if (!lifetime.isCurrent()) return ran;
    if (!event.propagation_stopped) ran = switch (kind) {
        // focus/blur fire at the target only and do not capture or bubble.
        .focus, .blur => blk: {
            const handled = invokeFocusListeners(target, kind, &event, .target);
            break :blk ran or handled;
        },
        .focus_in, .focus_out => blk: {
            const handled = dispatchFocusPathFast(target, kind, &event);
            break :blk ran or handled;
        },
    };
    if (!lifetime.isCurrent()) return ran;
    if (kind == .focus_in or kind == .focus_out) {
        if (!event.propagation_stopped) {
            if (invokeFocusListenerEntries(&document.document_listeners, kind, &event, .bubble, false)) ran = true;
        }
        if (!lifetime.isCurrent()) return ran;
        if (!event.propagation_stopped) {
            if (invokeFocusListenerEntries(&document.window_listeners, kind, &event, .bubble, false)) ran = true;
        }
    }
    return ran;
}

fn dispatchFocusPathFast(target: *dom.Node, kind: FocusKind, event: *FocusEvent) bool {
    var nodes: [max_stack_ancestors]*dom.Node = undefined;
    var count: usize = 0;
    var any_listeners = false;
    var cur: ?*dom.Node = target;
    while (cur) |node| : (cur = node.parent) {
        if (count == max_stack_ancestors) {
            return dispatchFocusPath(target, null, kind, event);
        }
        nodes[count] = node;
        count += 1;
        if (node.bits.has_listeners) any_listeners = true;
    }
    if (!any_listeners) return false;

    const lifetime = target.ownerDocument().currentGeneration();
    for (nodes[0..count]) |node| _ = node.retain();
    defer if (lifetime.isCurrent()) {
        for (nodes[0..count]) |node| node.release();
    };

    var ran = false;
    // Capture: root down to target.parent (indices count-1 down to 1).
    var i = count;
    while (i > 1) {
        i -= 1;
        if (!lifetime.isCurrent() or event.propagation_stopped) return ran;
        const node = nodes[i];
        if (!node.bits.has_listeners) continue;
        event.current_target = node;
        if (invokeFocusListeners(node, kind, event, .capture)) ran = true;
    }
    // Target: index 0.
    if (!lifetime.isCurrent() or event.propagation_stopped) return ran;
    if (nodes[0].bits.has_listeners) {
        event.current_target = nodes[0];
        if (invokeFocusListeners(nodes[0], kind, event, .target)) ran = true;
    }
    // Bubble: target.parent up to root (indices 1 to count-1).
    var j: usize = 1;
    while (j < count) : (j += 1) {
        if (!lifetime.isCurrent() or event.propagation_stopped) return ran;
        const node = nodes[j];
        if (!node.bits.has_listeners) continue;
        event.current_target = node;
        if (invokeFocusListeners(node, kind, event, .bubble)) ran = true;
    }
    return ran;
}

/// Capture the ancestor chain in stack frames before running any listener.
/// Each nested dispatch builds its own path, even when handlers move a subtree.
const FocusPath = struct {
    node: *dom.Node,
    child: ?*const FocusPath,

    fn dispatch(self: *const FocusPath, kind: FocusKind, event: *FocusEvent, generation: dom.Document.Generation) bool {
        var ran = false;
        if (self.child) |child| {
            if (self.invoke(kind, event, .capture, generation)) ran = true;
            if (event.propagation_stopped) return ran;
            if (child.dispatch(kind, event, generation)) ran = true;
            if (event.propagation_stopped) return ran;
            if (self.invoke(kind, event, .bubble, generation)) ran = true;
        } else {
            if (self.invoke(kind, event, .target, generation)) ran = true;
        }
        return ran;
    }

    fn invoke(self: *const FocusPath, kind: FocusKind, event: *FocusEvent, phase: Phase, generation: dom.Document.Generation) bool {
        if (!generation.isCurrent()) return false;
        const node = self.node;
        if (!node.bits.has_listeners) return false;
        event.current_target = node;
        return invokeFocusListeners(node, kind, event, phase);
    }
};

fn dispatchFocusPath(node: *dom.Node, child: ?*const FocusPath, kind: FocusKind, event: *FocusEvent) bool {
    const lifetime = node.ownerDocument().currentGeneration();
    _ = node.retain();
    defer if (lifetime.isCurrent()) node.release();
    const path = FocusPath{ .node = node, .child = child };
    if (node.parent) |parent| {
        return dispatchFocusPath(parent, &path, kind, event);
    } else {
        return path.dispatch(kind, event, lifetime);
    }
}

fn invokeFocusListeners(node: *dom.Node, kind: FocusKind, event: *FocusEvent, phase: Phase) bool {
    if (!node.bits.has_listeners) return false;
    return switch (phase) {
        .capture => invokeFocusPass(node, kind, event, .capture, true),
        // At the target, DOM runs capture listeners first (still reporting the
        // target phase), then the non-capture listeners. stopPropagation in the
        // capture group prevents the bubble group.
        .target => blk: {
            const lifetime = node.ownerDocument().currentGeneration();
            var ran = invokeFocusPass(node, kind, event, .target, true);
            if (!lifetime.isCurrent() or event.propagation_stopped) break :blk ran;
            if (invokeFocusPass(node, kind, event, .target, false)) ran = true;
            break :blk ran;
        },
        .bubble => invokeFocusPass(node, kind, event, .bubble, false),
    };
}

fn invokeFocusPass(
    node: *dom.Node,
    kind: FocusKind,
    event: *FocusEvent,
    phase: Phase,
    capture: bool,
) bool {
    if (!node.bits.has_listeners) return false;
    const rare = node.rareData() orelse return false;
    if (rare.listeners.items.len == 0) return false;
    var ran = false;
    var listeners = ListenerIterator.fromRare(node, rare);
    while (listeners.next()) |listener| {
        if (event.immediate_stopped) return ran;
        if (listener.capture != capture) continue;
        const handler = switch (kind) {
            .focus => listener.focus,
            .blur => listener.blur,
            .focus_in => listener.focus_in,
            .focus_out => listener.focus_out,
        } orelse continue;
        event.phase = phase;
        ran = true;
        handler(listener.context, event);
    }
    return ran;
}

fn isConnected(document: *const dom.Document, node: *const dom.Node) bool {
    const root = document.root orelse return false;
    return isInclusiveAncestor(root, node);
}

fn isInclusiveAncestor(ancestor: *const dom.Node, node: *const dom.Node) bool {
    var current: ?*const dom.Node = node;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate == ancestor) return true;
    }
    return false;
}
