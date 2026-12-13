// Shared command prompt for Minecode's native modal extensions. The same
// InputBox owns editing and byte offsets in headless replay and in the DOM.
// The fixed prompt label belongs to the mode entry, outside the editable value.
const std = @import("std");
const ui = @import("ui");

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

    pub fn handleKey(self: *CommandLine, event: *const ui.KeyEvent, engine: enum { helix, vim }) enum { editing, accept, cancel } {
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
