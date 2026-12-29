// Shared command prompt for Minecode's native modal extensions. The same
// InputBox owns editing and byte offsets in headless replay and in the DOM.
// The fixed prompt label belongs to the mode entry, outside the editable value.
const std = @import("std");
const ui = @import("ui");

const host = @import("modalHost.zig");
const WindowAction = @import("keymap.zig").WindowAction;

pub const Engine = enum { helix, vim };

pub const CommandLine = struct {
    input: ui.InputBox,

    pub fn init(allocator: std.mem.Allocator) CommandLine {
        var input = ui.InputBox.init(allocator);
        input.borderless = true;
        return .{ .input = input };
    }

    pub fn begin(self: *CommandLine) void {
        // A fresh prompt must not resurrect an earlier command via undo.
        const allocator = self.input.allocator;
        self.input.deinit();
        self.* = init(allocator);
        self.input.focused = true;
    }

    /// These commands operate on the active group or input without borrowing a
    /// text model. A close can synchronously release the invoking editor.
    pub fn executeWorkbench(command: []const u8, engine: Engine, window: host.IWindowService, commands: host.ICommandService) !enum { handled, closed, unhandled } {
        const eql = std.mem.eql;
        if (eql(u8, command, "q") or eql(u8, command, "q!")) {
            if (command.len == 1) try window.closeActiveGroup() else try window.forceCloseActiveGroup();
            return .closed;
        }
        if (eql(u8, command, "bd") or (engine == .helix and (eql(u8, command, "bc") or eql(u8, command, "bclose")))) {
            return if (try commands.execute("workbench.action.closeActiveEditor")) .closed else .handled;
        }
        if (eql(u8, command, "bn") or eql(u8, command, "bp")) {
            try window.switchTab(if (command[1] == 'n') 1 else -1);
        } else if (eql(u8, command, "sp")) {
            try WindowAction.hsplit.execute(window, commands);
        } else if (eql(u8, command, "vsp")) {
            try WindowAction.vsplit.execute(window, commands);
        } else if (std.mem.startsWith(u8, command, "e ")) {
            try window.openPath(std.mem.trim(u8, command[2..], " "));
        } else return .unhandled;
        return .handled;
    }

    pub fn handleKey(self: *CommandLine, event: *const ui.KeyEvent, engine: Engine) enum { editing, accept, cancel } {
        var key = event.*;
        const input = &self.input;
        switch (key.key) {
            .enter => return .accept,
            .escape => return .cancel,
            .backspace => if (engine == .vim and input.isEmpty()) return .cancel,
            .char => |ch| if (key.mods.ctrl) {
                switch (ch) {
                    'c', '[' => return .cancel,
                    'm', 'j' => return .accept,
                    'u' => {
                        if (input.cursor == 0) return .editing;
                        input.select(.{ .start = 0, .end = input.cursor });
                        key.key = .delete;
                    },
                    'w' => key.key = .backspace,
                    'h' => key = .{ .key = .backspace },
                    'b' => key = .{ .key = if (engine == .vim) .home else .left },
                    'e' => key = .{ .key = .end },
                    'a' => if (engine == .helix) {
                        key = .{ .key = .home };
                    },
                    'f' => if (engine == .helix) {
                        key = .{ .key = .right };
                    },
                    'd' => if (engine == .helix) {
                        key = .{ .key = .delete };
                    },
                    'k' => if (engine == .helix) {
                        const end = input.getValue().len;
                        if (input.cursor == end) return .editing;
                        input.select(.{ .start = input.cursor, .end = end });
                        key.key = .delete;
                    },
                    else => {},
                }
            },
            else => {},
        }
        _ = input.handleKey(&key);
        // Keep unbound keys in the prompt instead of editing the file.
        return .editing;
    }
};
