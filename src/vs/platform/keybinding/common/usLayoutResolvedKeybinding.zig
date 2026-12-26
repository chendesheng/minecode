// Port of `src/vs/platform/keybinding/common/usLayoutResolvedKeybinding.ts`.
//
// Terminal adaptation: the resolved labels/dispatch strings are computed at
// construction time by `BaseResolvedKeybinding`; `resolveKeybinding` returns an
// optional value instead of an array of zero or one element (the caller frees
// the copy of the key-code chords with `deinit`). The vtable callbacks ignore
// their context because the US layout mapping is static.
const std = @import("std");
const Allocator = std.mem.Allocator;
const key_codes = @import("../../../base/common/keyCodes.zig");
const key_bindings = @import("../../../base/common/keybindings.zig");
const platform = @import("../../../base/common/platform.zig");
const base_module = @import("baseResolvedKeybinding.zig");

const KeyCode = key_codes.KeyCode;
const ScanCode = key_codes.ScanCode;
const KeyCodeUtils = key_codes.KeyCodeUtils;
const NextChord = key_bindings.Chord;
const KeyCodeChord = key_bindings.KeyCodeChord;
const Keybinding = key_bindings.Keybinding;
const SingleModifierChord = key_bindings.SingleModifierChord;
const ResolvedKeybinding = key_bindings.ResolvedKeybinding;
const OperatingSystem = platform.OperatingSystem;
const BaseResolvedKeybinding = base_module.BaseResolvedKeybinding;

pub const USLayoutResolvedKeybinding = struct {
    base: BaseResolvedKeybinding(KeyCodeChord),
    chords: []const KeyCodeChord,

    /// Upstream returns zero or one resolved keybinding; `null` is the empty
    /// result. The caller owns the result and calls `deinit`.
    pub fn resolveKeybinding(allocator: Allocator, keybinding: Keybinding, os: OperatingSystem) !?USLayoutResolvedKeybinding {
        const chords = try allocator.alloc(KeyCodeChord, keybinding.chords.len);
        errdefer allocator.free(chords);
        for (keybinding.chords, 0..) |chord, index| {
            switch (chord) {
                .key_code => |key_code_chord| chords[index] = key_code_chord,
                .scan_code => |scan_code_chord| {
                    const key_code = scanCodeToKeyCode(scan_code_chord.scan_code);
                    if (key_code == .Unknown) {
                        allocator.free(chords);
                        return null;
                    }
                    chords[index] = KeyCodeChord.init(
                        scan_code_chord.ctrl_key,
                        scan_code_chord.shift_key,
                        scan_code_chord.alt_key,
                        scan_code_chord.meta_key,
                        key_code,
                    );
                },
            }
        }

        const base = BaseResolvedKeybinding(KeyCodeChord).init(allocator, os, chords, methods) catch |err| {
            allocator.free(chords);
            return err;
        };
        return USLayoutResolvedKeybinding{ .base = base, .chords = chords };
    }

    pub fn deinit(self: *USLayoutResolvedKeybinding) void {
        self.base.deinit();
        self.base.allocator.free(self.chords);
        self.chords = &.{};
    }

    pub fn interface(self: *USLayoutResolvedKeybinding) ResolvedKeybinding {
        return base_module.resolvedKeybindingInterface(KeyCodeChord, &self.base);
    }

    /// Do not call before checking for `KeyCode.Unknown`.
    fn scanCodeToKeyCode(scan_code: ScanCode) KeyCode {
        const immutable_key_code = key_codes.IMMUTABLE_CODE_TO_KEY_CODE[@intCast(@backingInt(scan_code))];
        if (immutable_key_code != .DependsOnKbLayout) return immutable_key_code;

        return switch (scan_code) {
            .KeyA => .KeyA,
            .KeyB => .KeyB,
            .KeyC => .KeyC,
            .KeyD => .KeyD,
            .KeyE => .KeyE,
            .KeyF => .KeyF,
            .KeyG => .KeyG,
            .KeyH => .KeyH,
            .KeyI => .KeyI,
            .KeyJ => .KeyJ,
            .KeyK => .KeyK,
            .KeyL => .KeyL,
            .KeyM => .KeyM,
            .KeyN => .KeyN,
            .KeyO => .KeyO,
            .KeyP => .KeyP,
            .KeyQ => .KeyQ,
            .KeyR => .KeyR,
            .KeyS => .KeyS,
            .KeyT => .KeyT,
            .KeyU => .KeyU,
            .KeyV => .KeyV,
            .KeyW => .KeyW,
            .KeyX => .KeyX,
            .KeyY => .KeyY,
            .KeyZ => .KeyZ,
            .Digit1 => .Digit1,
            .Digit2 => .Digit2,
            .Digit3 => .Digit3,
            .Digit4 => .Digit4,
            .Digit5 => .Digit5,
            .Digit6 => .Digit6,
            .Digit7 => .Digit7,
            .Digit8 => .Digit8,
            .Digit9 => .Digit9,
            .Digit0 => .Digit0,
            .Minus => .Minus,
            .Equal => .Equal,
            .BracketLeft => .BracketLeft,
            .BracketRight => .BracketRight,
            .Backslash => .Backslash,
            .IntlHash => .Unknown,
            .Semicolon => .Semicolon,
            .Quote => .Quote,
            .Backquote => .Backquote,
            .Comma => .Comma,
            .Period => .Period,
            .Slash => .Slash,
            .IntlBackslash => .IntlBackslash,
            else => .Unknown,
        };
    }

    fn keyCodeToUILabel(key_code: KeyCode, os: OperatingSystem) []const u8 {
        if (os == .Macintosh) {
            switch (key_code) {
                .LeftArrow => return "\u{2190}",
                .UpArrow => return "\u{2191}",
                .RightArrow => return "\u{2192}",
                .DownArrow => return "\u{2193}",
                else => {},
            }
        }
        return KeyCodeUtils.toString(key_code);
    }

    fn getLabel(_: *anyopaque, allocator: Allocator, os: OperatingSystem, chord: KeyCodeChord) anyerror![]u8 {
        if (chord.isDuplicateModifierCase()) return allocator.dupe(u8, "");
        return allocator.dupe(u8, keyCodeToUILabel(chord.key_code, os));
    }

    fn getAriaLabel(_: *anyopaque, allocator: Allocator, chord: KeyCodeChord) anyerror![]u8 {
        if (chord.isDuplicateModifierCase()) return allocator.dupe(u8, "");
        return allocator.dupe(u8, KeyCodeUtils.toString(chord.key_code));
    }

    fn getElectronAccelerator(_: *anyopaque, allocator: Allocator, chord: KeyCodeChord) anyerror!?[]u8 {
        const value = KeyCodeUtils.toElectronAccelerator(chord.key_code) orelse return null;
        return try allocator.dupe(u8, value);
    }

    fn getUserSettingsLabel(_: *anyopaque, allocator: Allocator, chord: KeyCodeChord) anyerror![]u8 {
        if (chord.isDuplicateModifierCase()) return allocator.dupe(u8, "");
        const result = KeyCodeUtils.toUserSettingsUS(chord.key_code);
        const lower = try allocator.dupe(u8, result);
        for (lower) |*character| character.* = std.ascii.toLower(character.*);
        return lower;
    }

    fn isWYSIWYG(_: *anyopaque, chord: KeyCodeChord) bool {
        _ = chord;
        return true;
    }

    fn isDuplicateModifierCase(chord: KeyCodeChord) bool {
        return chord.isDuplicateModifierCase();
    }

    fn getChordDispatch(_: *anyopaque, allocator: Allocator, chord: KeyCodeChord) anyerror!?[]u8 {
        return getDispatchStr(allocator, chord);
    }

    fn getSingleModifierChordDispatch(_: *anyopaque, chord: KeyCodeChord) ?SingleModifierChord {
        return singleModifierChordDispatch(chord);
    }

    /// Formats the upstream dispatch string into a stack buffer with zero heap
    /// allocations. Returns null for modifier-only chords.
    pub fn formatDispatchStr(buf: *[64]u8, chord: KeyCodeChord) ?[]const u8 {
        if (chord.isModifierKey()) return null;
        var pos: usize = 0;
        const append = struct {
            fn slice(dst: *[64]u8, cursor: *usize, text: []const u8) void {
                @memcpy(dst[cursor.* .. cursor.* + text.len], text);
                cursor.* += text.len;
            }
        }.slice;
        if (chord.ctrl_key) append(buf, &pos, "ctrl+");
        if (chord.shift_key) append(buf, &pos, "shift+");
        if (chord.alt_key) append(buf, &pos, "alt+");
        if (chord.meta_key) append(buf, &pos, "meta+");
        append(buf, &pos, KeyCodeUtils.toString(chord.key_code));
        return buf[0..pos];
    }

    /// Upstream `USLayoutResolvedKeybinding.getDispatchStr`. The caller owns the
    /// returned string.
    pub fn getDispatchStr(allocator: Allocator, chord: KeyCodeChord) !?[]u8 {
        var buf: [64]u8 = undefined;
        const formatted = formatDispatchStr(&buf, chord) orelse return null;
        return try allocator.dupe(u8, formatted);
    }

    /// Stack-allocated `ResolvedKeybinding` for a single decoded keyboard event.
    /// Avoids heap allocations on the per-keypress dispatch hot path while
    /// preserving the full `ResolvedKeybinding` interface contract.
    pub const StackSingleChord = struct {
        os: OperatingSystem,
        chord: KeyCodeChord,
        dispatch_buf: [64]u8 = undefined,
        dispatch_chords: [1]?[]const u8 = .{null},
        single_modifier: [1]?SingleModifierChord = .{null},
        label_buf: [64]u8 = undefined,
        label: ?[]const u8 = null,
        label_ready: bool = false,
        aria_buf: [64]u8 = undefined,
        aria_label: ?[]const u8 = null,
        aria_ready: bool = false,
        user_buf: [64]u8 = undefined,
        user_label: ?[]const u8 = null,
        user_ready: bool = false,
        electron_buf: [64]u8 = undefined,
        electron_label: ?[]const u8 = null,
        electron_ready: bool = false,
        resolved_chords: [1]key_bindings.ResolvedChord = undefined,

        pub fn init(os: OperatingSystem, chord: KeyCodeChord) StackSingleChord {
            var self = StackSingleChord{
                .os = os,
                .chord = chord,
                .single_modifier = .{singleModifierChordDispatch(chord)},
            };
            self.resolved_chords[0] = .{
                .ctrl_key = chord.ctrl_key,
                .shift_key = chord.shift_key,
                .alt_key = chord.alt_key,
                .meta_key = chord.meta_key,
                .key_label = if (chord.isDuplicateModifierCase()) "" else keyCodeToUILabel(chord.key_code, os),
                .key_aria_label = if (chord.isDuplicateModifierCase()) "" else KeyCodeUtils.toString(chord.key_code),
            };
            return self;
        }

        pub fn interface(self: *StackSingleChord) ResolvedKeybinding {
            self.dispatch_chords[0] = formatDispatchStr(&self.dispatch_buf, self.chord);
            return .{
                .context = self,
                .get_label_fn = getLabelFn,
                .get_aria_label_fn = getAriaLabelFn,
                .get_electron_accelerator_fn = getElectronFn,
                .get_user_settings_label_fn = getUserSettingsFn,
                .is_wysiwyg_fn = isWysiwygFn,
                .has_multiple_chords_fn = hasMultipleFn,
                .get_chords_fn = getChordsFn,
                .get_dispatch_chords_fn = getDispatchFn,
                .get_single_modifier_dispatch_chords_fn = getSingleModifierFn,
            };
        }

        fn formatLabelInto(buf: *[64]u8, chord: KeyCodeChord, key_text: []const u8, mod_labels: @import("../../../base/common/keybindingLabels.zig").ModifierLabels) []const u8 {
            var pos: usize = 0;
            var first = true;
            const appendPart = struct {
                fn part(dst: *[64]u8, cursor: *usize, first_ptr: *bool, sep: []const u8, value: []const u8) void {
                    if (!first_ptr.*) {
                        @memcpy(dst[cursor.* .. cursor.* + sep.len], sep);
                        cursor.* += sep.len;
                    }
                    @memcpy(dst[cursor.* .. cursor.* + value.len], value);
                    cursor.* += value.len;
                    first_ptr.* = false;
                }
            }.part;
            if (chord.ctrl_key) appendPart(buf, &pos, &first, mod_labels.separator, mod_labels.ctrl_key);
            if (chord.shift_key) appendPart(buf, &pos, &first, mod_labels.separator, mod_labels.shift_key);
            if (chord.alt_key) appendPart(buf, &pos, &first, mod_labels.separator, mod_labels.alt_key);
            if (chord.meta_key) appendPart(buf, &pos, &first, mod_labels.separator, mod_labels.meta_key);
            if (key_text.len != 0) appendPart(buf, &pos, &first, mod_labels.separator, key_text);
            return buf[0..pos];
        }

        fn getLabelFn(ctx: *anyopaque) ?[]const u8 {
            const self: *StackSingleChord = @ptrCast(@alignCast(ctx));
            if (!self.label_ready) {
                const key_text = if (self.chord.isDuplicateModifierCase()) "" else keyCodeToUILabel(self.chord.key_code, self.os);
                const labels_mod = @import("../../../base/common/keybindingLabels.zig");
                self.label = formatLabelInto(&self.label_buf, self.chord, key_text, labels_mod.UILabelProvider.labelsFor(self.os));
                self.label_ready = true;
            }
            return self.label;
        }

        fn getAriaLabelFn(ctx: *anyopaque) ?[]const u8 {
            const self: *StackSingleChord = @ptrCast(@alignCast(ctx));
            if (!self.aria_ready) {
                const key_text = if (self.chord.isDuplicateModifierCase()) "" else KeyCodeUtils.toString(self.chord.key_code);
                const labels_mod = @import("../../../base/common/keybindingLabels.zig");
                self.aria_label = formatLabelInto(&self.aria_buf, self.chord, key_text, labels_mod.AriaLabelProvider.labelsFor(self.os));
                self.aria_ready = true;
            }
            return self.aria_label;
        }

        fn getElectronFn(ctx: *anyopaque) ?[]const u8 {
            const self: *StackSingleChord = @ptrCast(@alignCast(ctx));
            if (!self.electron_ready) {
                if (self.chord.isDuplicateModifierCase()) {
                    self.electron_label = null;
                } else if (KeyCodeUtils.toElectronAccelerator(self.chord.key_code)) |key_text| {
                    const labels_mod = @import("../../../base/common/keybindingLabels.zig");
                    self.electron_label = formatLabelInto(&self.electron_buf, self.chord, key_text, labels_mod.ElectronAcceleratorLabelProvider.labelsFor(self.os));
                } else {
                    self.electron_label = null;
                }
                self.electron_ready = true;
            }
            return self.electron_label;
        }

        fn getUserSettingsFn(ctx: *anyopaque) ?[]const u8 {
            const self: *StackSingleChord = @ptrCast(@alignCast(ctx));
            if (!self.user_ready) {
                const labels_mod = @import("../../../base/common/keybindingLabels.zig");
                var lower_buf: [32]u8 = undefined;
                const key_text = if (self.chord.isDuplicateModifierCase()) "" else blk: {
                    const raw = KeyCodeUtils.toUserSettingsUS(self.chord.key_code);
                    for (raw, 0..) |ch, i| lower_buf[i] = std.ascii.toLower(ch);
                    break :blk lower_buf[0..raw.len];
                };
                self.user_label = formatLabelInto(&self.user_buf, self.chord, key_text, labels_mod.UserSettingsLabelProvider.labelsFor(self.os));
                self.user_ready = true;
            }
            return self.user_label;
        }

        fn isWysiwygFn(_: *anyopaque) bool {
            return true;
        }

        fn hasMultipleFn(_: *anyopaque) bool {
            return false;
        }

        fn getChordsFn(ctx: *anyopaque) []const key_bindings.ResolvedChord {
            const self: *StackSingleChord = @ptrCast(@alignCast(ctx));
            return &self.resolved_chords;
        }

        fn getDispatchFn(ctx: *anyopaque) []const ?[]const u8 {
            const self: *StackSingleChord = @ptrCast(@alignCast(ctx));
            return &self.dispatch_chords;
        }

        fn getSingleModifierFn(ctx: *anyopaque) []const ?SingleModifierChord {
            const self: *StackSingleChord = @ptrCast(@alignCast(ctx));
            return &self.single_modifier;
        }
    };

    fn singleModifierChordDispatch(chord: KeyCodeChord) ?SingleModifierChord {
        if (chord.key_code == .Ctrl and !chord.shift_key and !chord.alt_key and !chord.meta_key) return .ctrl;
        if (chord.key_code == .Shift and !chord.ctrl_key and !chord.alt_key and !chord.meta_key) return .shift;
        if (chord.key_code == .Alt and !chord.ctrl_key and !chord.shift_key and !chord.meta_key) return .alt;
        if (chord.key_code == .Meta and !chord.ctrl_key and !chord.shift_key and !chord.alt_key) return .meta;
        return null;
    }

    const methods = base_module.BaseResolvedKeybinding(KeyCodeChord).Methods{
        .context = undefined,
        .get_label = getLabel,
        .get_aria_label = getAriaLabel,
        .get_electron_accelerator = getElectronAccelerator,
        .get_user_settings_label = getUserSettingsLabel,
        .is_wysiwyg = isWYSIWYG,
        .is_duplicate_modifier_case = isDuplicateModifierCase,
        .get_chord_dispatch = getChordDispatch,
        .get_single_modifier_chord_dispatch = getSingleModifierChordDispatch,
    };
};
