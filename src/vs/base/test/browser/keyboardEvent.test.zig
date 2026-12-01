// Port of `src/vs/base/test/browser/keyboardEvent.test.ts`.
const std = @import("std");
const keyboard_event = @import("../../browser/keyboardEvent.zig");
const key_codes = @import("../../common/keyCodes.zig");
const KeyCode = key_codes.KeyCode;
const KeyMod = key_codes.KeyMod;
const StandardKeyboardEvent = keyboard_event.StandardKeyboardEvent;

fn encoded(key_code: KeyCode) u32 {
    return @intCast(@backingInt(key_code));
}

fn keydown(key_code: u32, is_composing: bool, ctrl_key: bool) StandardKeyboardEvent {
    return StandardKeyboardEvent.init(.{
        .key_code = key_code,
        .is_composing = is_composing,
        .ctrl_key = ctrl_key,
    });
}

test "StandardKeyboardEvent: reports the pressed key when no composition is in progress" {
    const event = keydown(13, false, false);
    try std.testing.expectEqual(KeyCode.Enter, event.key_code);
    try std.testing.expect(event.equals(encoded(KeyCode.Enter)));
}

test "StandardKeyboardEvent: normalizes the key code to KEY_IN_COMPOSITION while composing" {
    const event = keydown(13, true, false);
    try std.testing.expectEqual(KeyCode.KEY_IN_COMPOSITION, event.key_code);
    try std.testing.expect(!event.equals(encoded(KeyCode.Enter)));
}

test "StandardKeyboardEvent: normalizes modified keybindings while composing too" {
    const event = keydown(13, true, true);
    try std.testing.expect(!event.equals(KeyMod.CtrlCmd | encoded(KeyCode.Enter)));
}

test "StandardKeyboardEvent: keeps matching KEY_IN_COMPOSITION while composing" {
    for ([_]u32{ 229, 13 }) |key_code| {
        const event = keydown(key_code, true, false);
        try std.testing.expectEqual(KeyCode.KEY_IN_COMPOSITION, event.key_code);
        try std.testing.expect(event.equals(encoded(KeyCode.KEY_IN_COMPOSITION)));
    }
}

test "StandardKeyboardEvent: resolves to a chord that matches no keybinding while composing" {
    const event = keydown(13, true, false);
    try std.testing.expectEqual(KeyCode.KEY_IN_COMPOSITION, event.toKeyCodeChord().key_code);
}

test "StandardKeyboardEvent: exposes the ported platform event shape" {
    const event = StandardKeyboardEvent.init(.{
        .key = "j",
        .code = "KeyJ",
        .key_code = 74,
    });
    const platform_event = event.interface();
    try std.testing.expectEqual(KeyCode.KeyJ, platform_event.key_code);
    try std.testing.expectEqualStrings("KeyJ", platform_event.code);
    try std.testing.expect(!platform_event.ctrl);
}
