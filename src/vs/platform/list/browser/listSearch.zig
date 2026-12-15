// Terminal type-navigation (`/`) controller for registered `WorkbenchListWidget`s.
// Mirrors upstream `TypeNavigationController.onInput` in
// `src/vs/base/browser/ui/tree/abstractTree.ts`.
//
// Two modes mirror upstream `workbench.list.typeNavigationMode`: `automatic`
// also starts from a printable key when no keybinding matches, while `trigger`
// only starts via `list.triggerTypeNavigation` (or the Explorer `/` binding).
// Type navigation selects a matching row; it is not tree find's filter/highlight
// mode and never changes row visibility or decorations. The terminal shows the
// query in the sidebar title because upstream's type-ahead is invisible.
const std = @import("std");
const ui = @import("ui");
const list_service = @import("listService.zig");

pub const ListSearch = struct {
    active: bool = false,
    query: [128]u8 = undefined,
    query_len: usize = 0,
    /// Visible index selected when the input opened; Escape restores it.
    origin: ?usize = null,
    widget: ?list_service.WorkbenchListWidget = null,
    /// Equivalent of TypeNavigationController's per-list `inMultiChord`
    /// filter state. The first chord prefix suppresses automatic type
    /// navigation; the following key (even if printable) is not treated as
    /// type-navigation input.
    in_chord: bool = false,

    pub fn start(self: *ListSearch, widget: list_service.WorkbenchListWidget, sidebar_shown: bool) bool {
        const navigation = widget.type_navigation orelse return false;
        if (self.active) return false;
        if (!widget.focus.focused or !sidebar_shown) return false;
        self.* = .{
            .active = true,
            .widget = widget,
            .origin = navigation.selected_index(navigation.context),
        };
        return true;
    }

    pub fn stop(self: *ListSearch, restore: bool) bool {
        if (!self.active) return false;
        if (restore) if (self.widget) |widget| if (widget.type_navigation) |navigation| {
            if (self.origin) |index| navigation.select_index(navigation.context, index);
        };
        self.* = .{};
        return true;
    }

    pub const KeyOutcome = enum { unhandled, updated, closed };

    /// Routes one key to the `/` input. Returns `.unhandled` for keys the input
    /// does not own so regular sidebar handling continues.
    pub fn handleKey(self: *ListSearch, event: *const ui.KeyEvent) KeyOutcome {
        if (!self.active) return .unhandled;
        switch (event.key) {
            .escape => {
                _ = self.stop(true);
                return .closed;
            },
            .enter => {
                _ = self.stop(false);
                return .closed;
            },
            .backspace => {
                self.removeCodepoint();
                self.apply();
                return .updated;
            },
            .char => |codepoint| {
                if (event.mods.ctrl or event.mods.alt) return .unhandled;
                self.append(codepoint);
                self.apply();
                return .updated;
            },
            // Terminal printable input arrives as a text run, not one char event.
            .text => |text| {
                if (event.mods.ctrl or event.mods.alt) return .unhandled;
                var index: usize = 0;
                while (index < text.len) {
                    const len = std.unicode.utf8ByteSequenceLength(text[index]) catch break;
                    if (index + len > text.len) break;
                    const codepoint = std.unicode.utf8Decode(text[index..][0..len]) catch break;
                    self.append(codepoint);
                    index += len;
                }
                self.apply();
                return .updated;
            },
            else => return .unhandled,
        }
    }

    fn append(self: *ListSearch, codepoint: u21) void {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &buffer) catch return;
        if (self.query_len + len > self.query.len) return;
        @memcpy(self.query[self.query_len..][0..len], buffer[0..len]);
        self.query_len += len;
    }

    fn removeCodepoint(self: *ListSearch) void {
        if (self.query_len == 0) return;
        var index = self.query_len - 1;
        while (index > 0 and (self.query[index] & 0xC0) == 0x80) index -= 1;
        self.query_len = index;
    }

    /// Prefix match over the focused list's visible labels, starting at the
    /// current selection and wrapping once.
    fn apply(self: *ListSearch) void {
        const widget = self.widget orelse return;
        const navigation = widget.type_navigation orelse return;
        if (self.query_len == 0) return;
        const count = navigation.count(navigation.context);
        if (count == 0) return;
        const query = self.query[0..self.query_len];
        const start_index = navigation.selected_index(navigation.context) orelse 0;
        for (0..count) |offset| {
            const index = (start_index + offset) % count;
            const label = navigation.label(navigation.context, index) orelse continue;
            if (label.len < query.len) continue;
            if (!std.ascii.eqlIgnoreCase(label[0..query.len], query)) continue;
            navigation.select_index(navigation.context, index);
            return;
        }
    }
};

fn isPrintableCodepoint(codepoint: u21) bool {
    return codepoint > ' ' and codepoint != 0x7f and !(codepoint >= 0x80 and codepoint <= 0x9f);
}

/// Terminal counterpart of the workbench `keyboardNavigationDelegate` /
/// printable-character check. Printable text runs are ordered; modifiers and
/// paste input are not type-ahead input.
pub fn isPrintableInput(event: *const ui.KeyEvent) bool {
    if (event.from_paste or event.mods.ctrl or event.mods.alt) return false;
    switch (event.key) {
        .char => |codepoint| return isPrintableCodepoint(codepoint),
        .text => |text| {
            if (text.len == 0) return false;
            var index: usize = 0;
            while (index < text.len) {
                const len = std.unicode.utf8ByteSequenceLength(text[index]) catch return false;
                if (index + len > text.len) return false;
                const codepoint = std.unicode.utf8Decode(text[index..][0..len]) catch return false;
                if (!isPrintableCodepoint(codepoint)) return false;
                index += len;
            }
            return true;
        },
        else => return false,
    }
}
