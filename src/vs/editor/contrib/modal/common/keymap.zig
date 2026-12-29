// Minecode's native modal keymaps. The text engines consume prefix keys
// incrementally. Built-in extensions expose the same sequences as workbench
// chords on non-text controls, where there is no editor to receive "type".
const std = @import("std");
const Engine = @import("commandLine.zig").Engine;
const host = @import("modalHost.zig");

pub fn key(comptime ch: u21) []const u8 {
    const c: u8 = @intCast(ch);
    return if (std.ascii.isUpper(c)) "shift+" ++ &[_]u8{std.ascii.toLower(c)} else if (c == '?') "shift+/" else &[_]u8{c};
}

// These bindings have different targets on a text viewport and a viewer.
// Keep each key in one place while the owner implements the movement.
pub const control = struct {
    pub const half_down = 'd';
    pub const half_up = 'u';
    pub const page_down = 'f';
    pub const page_up = 'b';
    pub const backward = 'o';
    pub const forward = 'i';
    pub const window = 'w';
    pub const vim_down = 'e';
    pub const vim_up = 'y';
};

pub fn ctrl(comptime ch: u21) []const u8 {
    return "ctrl+" ++ key(ch);
}

pub const WindowAction = enum {
    jump_view_left,
    jump_view_down,
    jump_view_up,
    jump_view_right,
    rotate_view,
    hsplit,
    vsplit,
    wclose,
    transpose_view,
    wonly,
    swap_view_left,
    swap_view_down,
    swap_view_up,
    swap_view_right,
    equalize,

    pub fn command(self: WindowAction) ?[]const u8 {
        return switch (self) {
            .jump_view_left => "workbench.action.navigateLeft",
            .jump_view_down => "workbench.action.navigateDown",
            .jump_view_up => "workbench.action.navigateUp",
            .jump_view_right => "workbench.action.navigateRight",
            .rotate_view => "workbench.action.navigateEditorGroups",
            .hsplit => "workbench.action.splitEditorDown",
            .vsplit => "workbench.action.splitEditorRight",
            .swap_view_left => "workbench.action.moveActiveEditorGroupLeft",
            .swap_view_right => "workbench.action.moveActiveEditorGroupRight",
            .swap_view_up => "workbench.action.moveActiveEditorGroupUp",
            .swap_view_down => "workbench.action.moveActiveEditorGroupDown",
            .wonly => "workbench.action.joinAllGroups",
            .equalize => "workbench.action.evenEditorWidths",
            .wclose, .transpose_view => null,
        };
    }

    pub fn execute(self: WindowAction, window: host.IWindowService, commands: host.ICommandService) !void {
        switch (self) {
            .wclose => try window.closeActiveGroup(),
            .transpose_view => {
                const run = window.modal_action_fn orelse return window.setMessage("Helix: command unavailable");
                if (try run(window.context, .transpose_view, false)) |message| window.setMessage(message);
            },
            else => _ = try commands.execute(self.command().?),
        }
    }
};

pub const WindowBinding = struct { u21, WindowAction };
const common_window = [_]WindowBinding{
    .{ 'h', .jump_view_left }, .{ 'j', .jump_view_down }, .{ 'k', .jump_view_up }, .{ 'l', .jump_view_right },
    .{ 'w', .rotate_view },    .{ 's', .hsplit },         .{ 'v', .vsplit },       .{ 'q', .wclose },
    .{ 'c', .wclose },
};
const helix_window = common_window ++ [_]WindowBinding{
    .{ 't', .transpose_view },  .{ 'o', .wonly },          .{ 'W', .rotate_view },
    .{ 'H', .swap_view_left },  .{ 'J', .swap_view_down }, .{ 'K', .swap_view_up },
    .{ 'L', .swap_view_right }, .{ '=', .equalize },
};

pub fn windowBindings(comptime engine: Engine) []const WindowBinding {
    return if (engine == .helix) &helix_window else &common_window;
}

pub fn windowAction(comptime engine: Engine, char: u21) ?WindowAction {
    for (windowBindings(engine)) |binding| if (binding[0] == char) return binding[1];
    return null;
}

pub const TabBinding = struct { u21, i2 };
const helix_tabs = [_]TabBinding{ .{ 'n', 1 }, .{ 'p', -1 } };
const vim_tabs = [_]TabBinding{ .{ 't', 1 }, .{ 'T', -1 } };

pub fn tabBindings(comptime engine: Engine) []const TabBinding {
    return if (engine == .helix) &helix_tabs else &vim_tabs;
}
pub fn tabDirection(comptime engine: Engine, char: u21) ?i2 {
    for (tabBindings(engine)) |binding| if (binding[0] == char) return binding[1];
    return null;
}

pub const helix_end = 'e';
pub const vim_end = 'G';
