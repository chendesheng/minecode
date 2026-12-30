// Workbench adapters from the built-in extension host interfaces to the
// narrow editor-owned modal host contracts.
const std = @import("std");
const extension_api = @import("../common/extensionApi.zig");
const modal_host = @import("../../../editor/contrib/modal/common/modalHost.zig");

pub fn window(service: extension_api.IWindowService) modal_host.IWindowService {
    return .{
        .context = service.context,
        .set_message_fn = service.set_message_fn,
        .close_active_group_fn = service.close_active_group_fn,
        .force_close_active_group_fn = service.force_close_active_group_fn,
        .open_path_fn = service.open_path_fn,
        .switch_tab_fn = service.switch_tab_fn,
        .io = service.io,
        .working_directory_fn = service.working_directory_fn,
    };
}

pub fn commands(service: extension_api.ICommandService) modal_host.ICommandService {
    return .{
        .context = service.context,
        .execute_fn = service.execute_fn,
        .execute_with_argument_fn = service.execute_with_argument_fn,
        .execute_with_completion_fn = service.execute_with_completion_fn,
    };
}

pub fn history(service: extension_api.IHistoryService) modal_host.IHistoryService {
    return .{
        .context = service.context,
        .record_navigation_fn = service.record_navigation_fn,
        .go_back_fn = service.go_back_fn,
        .go_forward_fn = service.go_forward_fn,
    };
}

/// Extracts printable text from a `"type"` command invocation (typed
/// `TypeCommandArgs` or JSON `{ "text": "..." }`).
pub fn typeTextFromArgument(argument: extension_api.CommandArgument) ?[]const u8 {
    if (argument.as(extension_api.TypeCommandArgs)) |typed| return typed.text;
    if (argument.jsonArguments()) |values| {
        if (values.len > 0 and values[0] == .object) {
            if (values[0].object.get("text")) |text| {
                if (text == .string) return text.string;
            }
        }
    }
    if (argument.as(std.json.Value)) |value| {
        if (value.* == .object) {
            if (value.object.get("text")) |text| {
                if (text == .string) return text.string;
            }
        }
    }
    return null;
}

/// Extracts the key descriptor string from a modal keybinding command's `args`.
pub fn keyNameFromArgument(argument: extension_api.CommandArgument) ?[]const u8 {
    if (argument.jsonArguments()) |values| {
        if (values.len > 0 and values[0] == .string) return values[0].string;
    }
    if (argument.as(std.json.Value)) |value| {
        if (value.* == .string) return value.string;
    }
    return null;
}

/// Converts an explicit modal keybinding arg (e.g. `"escape"`, `"ctrl+w"`,
/// `"alt+shift+down"`, `"alt+:"`) into a `KeyInputEvent` for Vim/Helix engines.
pub fn keyInputEventFromName(name: []const u8) ?extension_api.KeyInputEvent {
    var rest = name;
    var mods: @import("ui").input.Modifiers = .{};
    while (true) {
        if (std.mem.startsWith(u8, rest, "ctrl+")) {
            mods.ctrl = true;
            rest = rest["ctrl+".len..];
        } else if (std.mem.startsWith(u8, rest, "alt+")) {
            mods.alt = true;
            rest = rest["alt+".len..];
        } else if (std.mem.startsWith(u8, rest, "shift+")) {
            mods.shift = true;
            rest = rest["shift+".len..];
        } else break;
    }
    if (std.mem.eql(u8, rest, "escape")) return .{ .key = .escape, .mods = mods };
    if (std.mem.eql(u8, rest, "enter")) return .{ .key = .enter, .mods = mods };
    if (std.mem.eql(u8, rest, "tab")) {
        if (mods.shift and !mods.ctrl and !mods.alt) return .{ .key = .backtab, .mods = .{} };
        return .{ .key = .tab, .mods = mods };
    }
    if (std.mem.eql(u8, rest, "backtab")) return .{ .key = .backtab, .mods = mods };
    if (std.mem.eql(u8, rest, "backspace")) return .{ .key = .backspace, .mods = mods };
    if (std.mem.eql(u8, rest, "delete")) return .{ .key = .delete, .mods = mods };
    if (std.mem.eql(u8, rest, "left")) return .{ .key = .left, .mods = mods };
    if (std.mem.eql(u8, rest, "right")) return .{ .key = .right, .mods = mods };
    if (std.mem.eql(u8, rest, "up")) return .{ .key = .up, .mods = mods };
    if (std.mem.eql(u8, rest, "down")) return .{ .key = .down, .mods = mods };
    if (std.mem.eql(u8, rest, "home")) return .{ .key = .home, .mods = mods };
    if (std.mem.eql(u8, rest, "end")) return .{ .key = .end, .mods = mods };
    if (std.mem.eql(u8, rest, "pageup")) return .{ .key = .page_up, .mods = mods };
    if (std.mem.eql(u8, rest, "pagedown")) return .{ .key = .page_down, .mods = mods };
    if (std.mem.eql(u8, rest, "space")) return .{ .key = .{ .char = ' ' }, .mods = mods };
    if (rest.len == 1) {
        return .{ .key = .{ .char = rest[0] }, .mods = mods };
    }
    return null;
}
