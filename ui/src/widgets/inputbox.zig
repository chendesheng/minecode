//! A single-line terminal input box.
//!
//! Terminal adaptation of `src/vs/base/browser/ui/inputbox/inputBox.ts`: the
//! browser input owns an `<input>` element, so the browser supplies selection,
//! clipboard, undo and horizontal scrolling. Here those are explicit: a
//! UTF-8 buffer with an anchor/cursor selection, `on_copy`/`on_paste` hooks
//! (the library never touches the system clipboard), snapshots for undo/redo,
//! and a horizontal caret-follow window that can be scrolled by the wheel or
//! dragged past the edge. The caret is a block: the cell of the character at
//! the caret is painted in reverse video, and a reverse-video space is the
//! block at the end of the value. It adds no cell between characters, so the
//! text does not shift when the caret moves. The editor owns the hardware
//! cursor.
//!
//! Focus is the caller's decision: a widget sets `focused` before rebuilding
//! and focuses the node returned by `build`. Key and mouse listeners are
//! re-added on every build because the view rebuilds its document tree per
//! frame. A left click places the caret, a held-button drag selects, and a
//! horizontal wheel scrolls the visible window.
//!
//! Terminal constraints: no system clipboard (the host wires `on_copy` /
//! `on_paste`, e.g. OSC 52), no double-click counts (the decoder reports no
//! click counts, so word selection by double-click is absent), no grapheme
//! segmentation (editing and selection are codepoint based), and Up/Down stay
//! host-owned for list/history navigation. Validation messages, action bars,
//! tooltips and browser form types belong to the host or the browser layer.

const std = @import("std");
const cell = @import("../render/cell.zig");
const dom = @import("../dom/dom.zig");
const scroll = @import("scroll.zig");
const style_mod = @import("../style/style.zig");
const terminal_width = @import("../text_width.zig");

const Allocator = std.mem.Allocator;
const Color = style_mod.Color;
const Document = dom.Document;
const ScrollWindow = scroll.ScrollWindow;
const event_mod = @import("../dom/event.zig");
const Key = event_mod.Key;
const KeyEvent = event_mod.KeyEvent;
const FocusEvent = event_mod.FocusEvent;
const Modifiers = event_mod.Modifiers;
const MouseEvent = event_mod.MouseEvent;
const Node = dom.Node;

pub const InputBox = struct {
    /// A selection range in byte offsets, normalized to `start <= end`.
    pub const Range = struct { start: usize, end: usize };

    const EditGroup = enum { none, insert, delete };
    const Snapshot = struct { value: []u8, cursor: usize, anchor: usize };
    const max_undo = 100;
    /// The block caret at the end of the value (or on a zero-width codepoint)
    /// needs a cell of its own; reverse video turns this space into the block.
    const caret_block = " ";

    allocator: Allocator,
    value: std.ArrayList(u8) = .empty,
    /// Byte offset of the caret inside `value`; always on a codepoint boundary.
    cursor: usize = 0,
    /// The fixed end of a selection while the caret moves. Equal to `cursor`
    /// when the selection is collapsed.
    anchor: usize = 0,
    /// First visible byte, derived from `scroll_x` for the current build.
    view_start: usize = 0,
    /// Horizontal window in whole terminal cells. The byte offset above maps
    /// the cell offset onto a codepoint boundary for rendering and hit tests.
    scroll_x: ScrollWindow = .{},
    focused: bool = false,
    /// A disabled box rejects keys, is not focusable and paints dim text.
    enabled: bool = true,
    /// Password input masks the value at the rendering boundary.
    password: bool = false,
    placeholder: []const u8 = "",
    /// Show the placeholder while the box is focused and empty. The block
    /// caret then covers the placeholder's first character in the placeholder
    /// colors instead of taking a cell before it. The quick pick and workbench
    /// search fields use this; the find bar shows only its caret when focused
    /// and empty.
    placeholder_when_focused: bool = false,
    /// Draw one terminal row with no frame: the dense inline field used inside
    /// toolbars and rows that draw their own chrome. This is the default so
    /// existing hosts keep their one-row layout. Set it to false for the
    /// framed form control: a one-cell border ring and one cell of horizontal
    /// padding around the content row, three rows tall.
    borderless: bool = true,
    color: ?Color = null,
    /// Background of the field. A framed box paints it inside the border.
    background: ?Color = null,
    /// Border color of the framed box; ignored when `borderless`.
    border_color: ?Color = null,
    /// Border color while the box owns focus. Null keeps `border_color`.
    /// Ignored when `borderless`.
    focus_border_color: ?Color = null,
    /// Background while the box owns focus. A borderless box uses it as its
    /// focus cue; a framed box paints the content row with it.
    focus_background: ?Color = null,
    placeholder_color: ?Color = null,
    /// Selection colors. With no background the selected run uses reverse
    /// video, which works in every terminal theme.
    selection_background: ?Color = null,
    selection_foreground: ?Color = null,
    /// The node built for the last frame, used to map pointer cells back into
    /// the value. Rebuilt every frame; `node_document` and `node_generation`
    /// keep it from being dereferenced after `Document.clear` reset the arena.
    node: ?*Node = null,
    node_document: ?*Document = null,
    node_generation: u64 = 0,
    node_serial: u64 = 0,

    /// Whether layout should keep the caret inside the visible window. Manual
    /// scrolling clears it; edits, caret moves and resizes re-arm it.
    follow_caret: bool = true,
    last_cursor: usize = 0,
    last_width: usize = 0,
    last_focused: bool = false,
    mouse_selecting: bool = false,

    undo_stack: std.ArrayList(Snapshot) = .empty,
    redo_stack: std.ArrayList(Snapshot) = .empty,
    last_edit_group: EditGroup = .none,

    callback_context: ?*anyopaque = null,
    on_change: ?*const fn (context: ?*anyopaque, value: []const u8) void = null,
    on_enter: ?*const fn (context: ?*anyopaque) void = null,
    on_escape: ?*const fn (context: ?*anyopaque) void = null,
    /// Receives the selected text for Ctrl-C/Ctrl-X. The slice borrows `value`
    /// and is only valid for the duration of the callback.
    on_copy: ?*const fn (context: ?*anyopaque, text: []const u8) void = null,
    /// Returns the text to insert for Ctrl-V, or null for none. The returned
    /// slice only needs to remain valid for the duration of the call.
    on_paste: ?*const fn (context: ?*anyopaque) ?[]const u8 = null,

    pub fn init(allocator: Allocator) InputBox {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *InputBox) void {
        self.clearHistory();
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.value.deinit(self.allocator);
    }

    pub fn getValue(self: *const InputBox) []const u8 {
        return self.value.items;
    }

    pub fn isEmpty(self: *const InputBox) bool {
        return self.value.items.len == 0;
    }

    /// Replaces the whole value. Control characters are stripped so the value
    /// always stays on one line. The caret moves to the end, the selection
    /// collapses and the edit history is reset. Setting the same value is a
    /// no-op: the caret, selection and history are left untouched.
    pub fn setValue(self: *InputBox, value: []const u8) !void {
        if (isCleanUtf8(value)) {
            if (std.mem.eql(u8, self.value.items, value)) return;
            self.clearHistory();
            try self.value.ensureTotalCapacity(self.allocator, value.len);
            self.value.clearRetainingCapacity();
            self.value.appendSliceAssumeCapacity(value);
        } else {
            var sanitized = try self.sanitize(value);
            defer sanitized.deinit(self.allocator);
            if (std.mem.eql(u8, self.value.items, sanitized.items)) return;

            self.clearHistory();
            self.value.deinit(self.allocator);
            self.value = sanitized;
            sanitized = .empty;
        }
        self.cursor = self.value.items.len;
        self.anchor = self.cursor;
        self.view_start = 0;
        self.scroll_x.offset = 0;
        self.follow_caret = true;
        self.last_edit_group = .none;
        self.notifyChange();
    }

    pub fn clear(self: *InputBox) !void {
        try self.setValue("");
    }

    /// Selects `range` (null selects everything). Offsets are clamped to the
    /// value and snapped to codepoint boundaries.
    pub fn select(self: *InputBox, range: ?Range) void {
        const len = self.value.items.len;
        if (range) |requested| {
            var start = self.clampBoundary(@min(requested.start, len));
            var end = self.clampBoundary(@min(requested.end, len));
            if (start > end) std.mem.swap(usize, &start, &end);
            self.anchor = start;
            self.cursor = end;
        } else {
            self.anchor = 0;
            self.cursor = len;
        }
        self.follow_caret = true;
        self.last_edit_group = .none;
    }

    pub fn selectAll(self: *InputBox) void {
        self.select(null);
    }

    pub fn getSelection(self: *const InputBox) ?Range {
        return .{ .start = self.selectionStart(), .end = self.selectionEnd() };
    }

    /// True when the selection is collapsed at the end of the value, as the
    /// browser's `selectionStart === selectionEnd === value.length`.
    pub fn isSelectionAtEnd(self: *const InputBox) bool {
        const len = self.value.items.len;
        return self.anchor == len and self.cursor == len;
    }

    /// Inserts text at the caret, replacing the selection. This is the
    /// terminal counterpart of the upstream input's `insertAtCursor` and is
    /// used by hosts that accept suggestions. Control characters are filtered.
    pub fn insertAtCursor(self: *InputBox, text: []const u8) !void {
        self.clampState();
        self.last_edit_group = .none;
        try self.insertText(text);
        self.last_edit_group = .none;
    }

    pub fn setEnabled(self: *InputBox, enabled: bool) void {
        if (enabled) self.enable() else self.disable();
    }

    pub fn enable(self: *InputBox) void {
        self.enabled = true;
        if (self.liveNode()) |node| node.asElement().focusable = true;
    }

    /// Disables the box and drops the focused flag. When the last built node
    /// is the document's active element the document is blurred too, so keys
    /// cannot leak to the editor behind the widget.
    pub fn disable(self: *InputBox) void {
        self.enabled = false;
        self.focused = false;
        self.last_edit_group = .none;
        if (self.liveNode()) |node| {
            node.asElement().focusable = false;
            node.blur();
        }
    }

    /// Handles an editing key. Returns true when the input consumed it; the
    /// caller then stops the event from reaching the editor.
    pub fn handleKey(self: *InputBox, event: *KeyEvent) bool {
        if (!self.focused or !self.enabled) return false;
        self.clampState();

        var handled = true;
        switch (event.key) {
            .text => |text| {
                self.insertText(text) catch {};
            },
            .char => |ch| {
                if (event.mods.ctrl or event.mods.alt) {
                    // Chords belong to the input while it owns the keyboard.
                    // Unknown ones are consumed as no-ops so they cannot edit
                    // the document behind the widget.
                    self.handleChord(ch, event.mods);
                } else if (ch >= 0x20 and ch != 0x7f) {
                    var buffer: [4]u8 = undefined;
                    const length = std.unicode.utf8Encode(ch, &buffer) catch 0;
                    if (length > 0) self.insertText(buffer[0..length]) catch {};
                }
            },
            .backspace => {
                self.deleteBackward(event.mods.ctrl or event.mods.alt) catch {};
            },
            .delete => {
                self.deleteForward(event.mods.ctrl or event.mods.alt) catch {};
            },
            .left => self.moveHorizontal(false, event.mods.shift, event.mods.ctrl or event.mods.alt),
            .right => self.moveHorizontal(true, event.mods.shift, event.mods.ctrl or event.mods.alt),
            .home => self.moveTo(0, event.mods.shift),
            .end => self.moveTo(self.value.items.len, event.mods.shift),
            .enter => {
                self.last_edit_group = .none;
                if (self.on_enter) |callback| callback(self.callback_context);
            },
            .escape => {
                self.last_edit_group = .none;
                if (self.on_escape) |callback| callback(self.callback_context);
            },
            .paste_start, .paste_end => {},
            else => handled = false,
        }

        if (handled) {
            event.stopPropagation();
            event.preventDefault();
        }
        return handled;
    }

    /// Builds the text run for a box `width` cells wide. The returned root is
    /// focusable; the caller is responsible for focusing it (the box listens
    /// for focus/blur and keeps `focused` in sync after that). A framed box
    /// spends four of those cells on its border ring and padding; a dense box
    /// uses the whole width for text.
    pub fn build(self: *InputBox, doc: *Document, width: usize) !*Node {
        const text_width = self.textWidth(width);
        const root = try doc.createElement(.div);
        root.asElement().focusable = self.enabled;
        self.node = root;
        self.node_document = doc;
        self.node_generation = doc.generation;
        self.node_serial = root.serial;
        root.setStyle(self.rootStyle(text_width));
        // A click places the caret; dragging with the button held selects.
        // The press is not canceled, so the host's press-to-focus still runs.
        // A horizontal wheel scrolls the visible window.
        try root.addEventListener(.{
            .context = self,
            .key_down = onKey,
            .focus = onFocus,
            .blur = onBlur,
            .mouse_down = onMouse,
            .mouse_move = onMouse,
            .wheel = onMouse,
        });

        if (self.focused != self.last_focused) {
            self.follow_caret = true;
            self.last_edit_group = .none;
            self.last_focused = self.focused;
        }

        if (self.value.items.len == 0 and
            (!self.focused or !self.enabled or self.placeholder_when_focused))
        {
            const show_caret = self.focused and self.enabled;
            if (self.placeholder.len > 0) {
                try self.appendPlaceholder(doc, root, show_caret);
            } else if (show_caret) {
                try appendText(doc, root, caret_block, self.caretStyle());
            }
            self.view_start = 0;
            self.scroll_x.offset = 0;
            self.last_cursor = self.cursor;
            self.last_width = text_width;
            return root;
        }

        if (!self.focused or !self.enabled) {
            self.view_start = 0;
            self.scroll_x.offset = 0;
            self.follow_caret = true;
            self.last_cursor = self.cursor;
            self.last_width = text_width;
            try self.appendValue(doc, root, self.value.items, self.baseStyle());
            return root;
        }

        self.clampState();
        const len = self.value.items.len;

        // Hosts and tests can write `view_start` directly; derive the cell
        // window before caret-follow so the current scroll position is honored.
        self.syncScrollToViewStart(doc);

        const caret_changed = self.cursor != self.last_cursor;
        const width_changed = text_width != self.last_width;
        if (text_width > 0 and (self.follow_caret or caret_changed or width_changed)) {
            self.ensureCaretVisible(doc, text_width);
            self.follow_caret = false;
        }
        self.last_cursor = self.cursor;
        self.last_width = text_width;

        const start = self.view_start;
        if (self.hasSelection()) {
            const visible_start = @max(start, self.selectionStart());
            const visible_end = @min(self.selectionEnd(), len);
            if (visible_end <= visible_start) {
                try self.appendValue(doc, root, self.value.items[start..], self.baseStyle());
                return root;
            }
            if (visible_start > start) {
                try self.appendValue(doc, root, self.value.items[start..visible_start], self.baseStyle());
            }
            try self.appendValue(doc, root, self.value.items[visible_start..visible_end], self.selectionStyle());
            if (visible_end < len) {
                try self.appendValue(doc, root, self.value.items[visible_end..], self.baseStyle());
            }
            return root;
        }

        if (self.cursor < start) {
            // A manual scroll can leave the caret outside the window.
            try self.appendValue(doc, root, self.value.items[start..], self.baseStyle());
            return root;
        }

        const before = self.value.items[start..self.cursor];
        try self.appendValue(doc, root, before, self.baseStyle());
        if (self.cursor < len) {
            // The block inverts the character under the caret in its own cell.
            const caret_end = self.nextBoundaryAt(self.cursor);
            const caret_text = self.value.items[self.cursor..caret_end];
            if (self.measureValue(doc, caret_text) == 0) {
                // A zero-width codepoint has no cell to invert; it folds into
                // the preceding cell, so keep the base style and paint the
                // block in the cell after it.
                try self.appendValue(doc, root, caret_text, self.baseStyle());
                try appendText(doc, root, caret_block, self.caretStyle());
            } else {
                try self.appendValue(doc, root, caret_text, self.caretStyle());
            }
            try self.appendValue(doc, root, self.value.items[caret_end..], self.baseStyle());
        } else {
            try appendText(doc, root, caret_block, self.caretStyle());
        }

        return root;
    }

    /// Maps a pointer event inside the box to a byte caret. A press collapses
    /// the selection (Shift extends it), held-button motion extends it, and a
    /// horizontal wheel scrolls the visible window.
    pub fn handleMouse(self: *InputBox, event: *MouseEvent) bool {
        if (!self.enabled) return false;
        const root = self.liveNode() orelse return false;
        const doc = root.document;

        switch (event.kind) {
            .wheel => {
                if (event.delta_x == 0) return false;
                _ = self.scrollBy(doc, event.delta_x);
                return true;
            },
            .down, .move => {
                if (event.button != .left) return false;
                const left = cell.snap(root.asElement().rect.x);
                // The text starts after the border and left padding.
                const local = event.x -| (left + self.textInset());

                if (event.kind == .down) {
                    self.mouse_selecting = true;
                    const position = self.caretAtCell(doc, local);
                    if (event.mods.shift) {
                        self.cursor = position;
                    } else {
                        self.anchor = position;
                        self.cursor = position;
                    }
                    self.follow_caret = true;
                    self.last_edit_group = .none;
                    return true;
                }

                if (event.x < left) {
                    if (self.mouse_selecting) {
                        _ = self.scrollBy(doc, -1);
                        self.cursor = self.view_start;
                        self.follow_caret = true;
                    }
                    return true;
                }
                if (self.last_width > 0 and local >= self.last_width) {
                    if (self.mouse_selecting) {
                        _ = self.scrollBy(doc, 1);
                        self.cursor = self.caretAtCell(doc, self.last_width);
                        self.follow_caret = true;
                    }
                    return true;
                }

                const position = self.caretAtCell(doc, local);
                if (self.mouse_selecting) {
                    self.cursor = position;
                } else {
                    self.anchor = position;
                    self.cursor = position;
                }
                self.follow_caret = true;
                return true;
            },
            else => return false,
        }
    }

    /// Scrolls the visible window by roughly `delta_cells` cells. Positive
    /// values move the window right. Returns whether the window moved.
    pub fn scrollBy(self: *InputBox, doc: *Document, delta_cells: isize) bool {
        if (delta_cells == 0 or self.value.items.len == 0) return false;
        const before = self.view_start;
        self.scroll_x.setExtents(0, self.measureValue(doc, self.value.items));
        const delta: i32 = @intCast(std.math.clamp(
            delta_cells,
            @as(isize, std.math.minInt(i32)),
            @as(isize, std.math.maxInt(i32)),
        ));
        _ = self.scroll_x.scrollBy(delta);
        self.syncViewStartToScroll(doc);
        self.follow_caret = false;
        self.last_edit_group = .none;
        return before != self.view_start;
    }

    /// First visible cell of the horizontal window.
    pub fn scrollLeft(self: *const InputBox) usize {
        return self.scroll_x.offset;
    }

    /// Sets the horizontal window in cells, clamped to the value width.
    pub fn scrollTo(self: *InputBox, doc: *Document, cell_offset: usize) bool {
        const before = self.view_start;
        self.scroll_x.setExtents(0, self.measureValue(doc, self.value.items));
        _ = self.scroll_x.scrollTo(cell_offset);
        self.syncViewStartToScroll(doc);
        self.follow_caret = false;
        self.last_edit_group = .none;
        return before != self.view_start;
    }

    fn baseStyle(self: *const InputBox) style_mod.Style {
        return .{ .color = self.color };
    }

    fn placeholderStyle(self: *const InputBox) style_mod.Style {
        return .{ .color = self.placeholder_color, .dim = true };
    }

    fn placeholderCaretStyle(self: *const InputBox) style_mod.Style {
        var style = self.placeholderStyle();
        style.reverse = true;
        return style;
    }

    /// Appends the placeholder. With `show_caret`, the block caret covers its
    /// first visible cluster in the placeholder colors instead of taking a
    /// cell before it, so the placeholder never shifts when the box gains
    /// focus.
    fn appendPlaceholder(self: *InputBox, doc: *Document, root: *Node, show_caret: bool) !void {
        const style = self.placeholderStyle();
        if (!show_caret) return appendText(doc, root, self.placeholder, style);

        var iterator = terminal_width.iterator(self.placeholder);
        defer iterator.deinit();
        var leading: usize = 0;
        while (try iterator.next()) |cluster| {
            if (cluster.columns == 0) {
                leading += cluster.bytes.len;
                continue;
            }
            try appendText(doc, root, self.placeholder[0..leading], style);
            try appendText(doc, root, cluster.bytes, self.placeholderCaretStyle());
            try appendText(doc, root, self.placeholder[leading + cluster.bytes.len ..], style);
            return;
        }
        // A placeholder made only of zero-width clusters has no cell to
        // invert; the caret still needs one.
        try appendText(doc, root, self.placeholder, style);
        try appendText(doc, root, caret_block, self.placeholderCaretStyle());
    }

    /// Cells available for text inside an outer width of `width`. A framed box
    /// spends two cells on the border ring and two on horizontal padding.
    fn textWidth(self: *const InputBox, width: usize) usize {
        return if (self.borderless) width else width -| 4;
    }

    /// Cells between the control's left edge and its text: the left border and
    /// padding of a framed box.
    fn textInset(self: *const InputBox) usize {
        return if (self.borderless) 0 else 2;
    }

    fn backgroundFor(self: *const InputBox, focused: bool) ?Color {
        return if (focused) self.focus_background orelse self.background else self.background;
    }

    fn borderColorFor(self: *const InputBox, focused: bool) ?Color {
        return if (focused) self.focus_border_color orelse self.border_color else self.border_color;
    }

    fn rootStyle(self: *const InputBox, text_width: usize) style_mod.Style {
        var style: style_mod.Style = .{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = if (self.borderless) .{ .percent = 100 } else .{ .cells = @floatFromInt(text_width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .color = self.color,
            .background = self.backgroundFor(self.focused),
            .white_space = .pre,
            .dim = !self.enabled,
            // The browser's text input keeps the I-beam cursor over its text.
            .pointer = .text,
        };
        if (!self.borderless) {
            style.border = style_mod.EdgeDecl.all(1);
            style.border_color = self.borderColorFor(self.focused);
            style.padding = .{ .left = 1, .right = 1 };
        }
        return style;
    }

    /// Repaints the focus-dependent chrome of the built node, so a host that
    /// focuses or blurs the box without rebuilding still gets the focus border
    /// and background.
    fn updateRootStyle(self: *InputBox) void {
        const node = self.liveNode() orelse return;
        var style = node.style().*;
        if (self.focused) {
            if (self.focus_background) |color| style.background = color;
        } else if (self.background) |color| {
            style.background = color;
        } else if (self.focus_background != null) {
            style.background = null;
        }
        if (!self.borderless) style.border_color = self.borderColorFor(self.focused);
        node.setStyle(style);
    }

    /// The block caret inverts the cell under it, the terminal form of the
    /// browser's caret. Reverse video follows the box colors, so the block is
    /// visible with any theme.
    fn caretStyle(self: *const InputBox) style_mod.Style {
        return .{ .color = self.color, .reverse = true };
    }

    fn selectionStyle(self: *const InputBox) style_mod.Style {
        if (self.selection_background) |background| {
            return .{
                .color = self.selection_foreground orelse self.color,
                .background = background,
            };
        }
        return .{
            .color = self.selection_foreground orelse self.color,
            .reverse = true,
        };
    }

    fn selectionStart(self: *const InputBox) usize {
        return @min(self.anchor, self.cursor);
    }

    fn selectionEnd(self: *const InputBox) usize {
        return @max(self.anchor, self.cursor);
    }

    fn hasSelection(self: *const InputBox) bool {
        return self.anchor != self.cursor;
    }

    fn moveHorizontal(self: *InputBox, right: bool, extend: bool, word: bool) void {
        if (!extend and self.hasSelection()) {
            // A plain arrow collapses the selection to its corresponding end.
            self.cursor = if (right) self.selectionEnd() else self.selectionStart();
            self.anchor = self.cursor;
        } else {
            if (right) {
                self.cursor = if (word) self.nextWord(self.cursor) else self.nextBoundary(self.cursor);
            } else {
                self.cursor = if (word) self.previousWord(self.cursor) else self.previousBoundary(self.cursor);
            }
            if (!extend) self.anchor = self.cursor;
        }
        self.follow_caret = true;
        self.last_edit_group = .none;
    }

    fn moveTo(self: *InputBox, position: usize, extend: bool) void {
        self.cursor = position;
        if (!extend) self.anchor = position;
        self.follow_caret = true;
        self.last_edit_group = .none;
    }

    fn handleChord(self: *InputBox, ch: u21, mods: Modifiers) void {
        if (!(mods.ctrl and !mods.alt)) return;
        switch (ch) {
            'a', 'A' => self.select(null),
            'c', 'C' => self.copySelection(),
            'x', 'X' => self.cutSelection() catch {},
            'v', 'V' => self.pasteClipboard() catch {},
            'z', 'Z' => if (mods.shift) self.redo() else self.undo(),
            'y', 'Y' => self.redo(),
            else => {},
        }
    }

    fn measureValue(self: *const InputBox, doc: *Document, value: []const u8) usize {
        if (!self.password) return doc.measureText(value);
        var count: usize = 0;
        for (value) |byte| if (byte & 0xc0 != 0x80) {
            count += 1;
        };
        return count;
    }

    fn appendValue(self: *InputBox, doc: *Document, root: *Node, value: []const u8, style: style_mod.Style) !void {
        if (!self.password) return appendText(doc, root, value, style);
        const mask = try self.allocator.alloc(u8, self.measureValue(doc, value));
        defer self.allocator.free(mask);
        @memset(mask, '*');
        try appendText(doc, root, mask, style);
    }

    fn copySelection(self: *InputBox) void {
        if (self.password) return;
        if (!self.hasSelection()) return;
        const callback = self.on_copy orelse return;
        callback(self.callback_context, self.value.items[self.selectionStart()..self.selectionEnd()]);
    }

    fn cutSelection(self: *InputBox) !void {
        if (self.password) return;
        if (!self.hasSelection()) return;
        const callback = self.on_copy orelse return;
        const start = self.selectionStart();
        const end = self.selectionEnd();
        callback(self.callback_context, self.value.items[start..end]);
        self.last_edit_group = .none;
        _ = try self.applyEdit(.delete, start, end, "");
        self.last_edit_group = .none;
    }

    fn pasteClipboard(self: *InputBox) !void {
        const callback = self.on_paste orelse return;
        const text = callback(self.callback_context) orelse return;
        self.last_edit_group = .none;
        try self.insertText(text);
        self.last_edit_group = .none;
    }

    fn insertText(self: *InputBox, text: []const u8) !void {
        if (text.len == 0) return;
        if (isCleanUtf8(text)) {
            _ = try self.applyEdit(
                .insert,
                self.selectionStart(),
                self.selectionEnd(),
                text,
            );
            return;
        }
        var filtered = try self.sanitize(text);
        defer filtered.deinit(self.allocator);
        if (filtered.items.len == 0) return;
        _ = try self.applyEdit(
            .insert,
            self.selectionStart(),
            self.selectionEnd(),
            filtered.items,
        );
    }

    fn deleteBackward(self: *InputBox, word: bool) !void {
        const len = self.value.items.len;
        if (self.cursor > len) self.cursor = len;
        const start = self.selectionStart();
        const end = self.selectionEnd();
        if (start != end) {
            _ = try self.applyEdit(.delete, start, end, "");
            return;
        }
        if (self.cursor == 0) return;
        const from = if (word) self.previousWord(self.cursor) else self.previousBoundary(self.cursor);
        _ = try self.applyEdit(.delete, from, self.cursor, "");
    }

    fn deleteForward(self: *InputBox, word: bool) !void {
        const len = self.value.items.len;
        if (self.cursor > len) self.cursor = len;
        const start = self.selectionStart();
        const end = self.selectionEnd();
        if (start != end) {
            _ = try self.applyEdit(.delete, start, end, "");
            return;
        }
        if (self.cursor >= len) return;
        const to = if (word) self.nextWord(self.cursor) else self.nextBoundary(self.cursor);
        _ = try self.applyEdit(.delete, self.cursor, to, "");
    }

    fn applyEdit(self: *InputBox, group: EditGroup, start: usize, end: usize, text: []const u8) !bool {
        // Consecutive edits of the same kind share the snapshot taken at the
        // start of the group; only the first edit in a group needs a copy.
        const coalescing = self.last_edit_group == group and self.undo_stack.items.len > 0;
        const snapshot = if (coalescing) null else (self.captureSnapshot() catch null);
        self.value.replaceRange(self.allocator, start, end - start, text) catch |err| {
            if (snapshot) |state| self.allocator.free(state.value);
            return err;
        };
        self.recordUndo(group, snapshot);
        self.cursor = start + text.len;
        self.anchor = self.cursor;
        self.follow_caret = true;
        self.notifyChange();
        return true;
    }

    fn captureSnapshot(self: *InputBox) !Snapshot {
        return .{
            .value = try self.allocator.dupe(u8, self.value.items),
            .cursor = self.cursor,
            .anchor = self.anchor,
        };
    }

    fn recordUndo(self: *InputBox, group: EditGroup, snapshot: ?Snapshot) void {
        if (self.last_edit_group == group and self.undo_stack.items.len > 0) {
            if (snapshot) |state| self.allocator.free(state.value);
            return;
        }
        if (snapshot) |state| {
            self.pushSnapshot(&self.undo_stack, state) catch {
                self.allocator.free(state.value);
                self.last_edit_group = .none;
                return;
            };
            self.freeSnapshots(&self.redo_stack);
            self.last_edit_group = group;
        } else {
            self.last_edit_group = .none;
        }
    }

    fn pushSnapshot(self: *InputBox, stack: *std.ArrayList(Snapshot), snapshot: Snapshot) !void {
        if (stack.items.len >= max_undo) {
            self.allocator.free(stack.items[0].value);
            _ = stack.orderedRemove(0);
        }
        try stack.append(self.allocator, snapshot);
    }

    fn freeSnapshots(self: *InputBox, stack: *std.ArrayList(Snapshot)) void {
        for (stack.items) |snapshot| self.allocator.free(snapshot.value);
        stack.clearRetainingCapacity();
    }

    fn clearHistory(self: *InputBox) void {
        self.freeSnapshots(&self.undo_stack);
        self.freeSnapshots(&self.redo_stack);
        self.last_edit_group = .none;
    }

    fn undo(self: *InputBox) void {
        self.last_edit_group = .none;
        const snapshot = self.undo_stack.pop() orelse return;
        const current = self.captureSnapshot() catch null;
        if (current) |state| {
            self.pushSnapshot(&self.redo_stack, state) catch self.allocator.free(state.value);
        }
        self.restoreSnapshot(snapshot);
    }

    fn redo(self: *InputBox) void {
        self.last_edit_group = .none;
        const snapshot = self.redo_stack.pop() orelse return;
        const current = self.captureSnapshot() catch null;
        if (current) |state| {
            self.pushSnapshot(&self.undo_stack, state) catch self.allocator.free(state.value);
        }
        self.restoreSnapshot(snapshot);
    }

    fn restoreSnapshot(self: *InputBox, snapshot: Snapshot) void {
        defer self.allocator.free(snapshot.value);
        self.value.ensureTotalCapacity(self.allocator, snapshot.value.len) catch return;
        const changed = !std.mem.eql(u8, self.value.items, snapshot.value);
        self.value.clearRetainingCapacity();
        self.value.appendSliceAssumeCapacity(snapshot.value);
        self.cursor = @min(snapshot.cursor, self.value.items.len);
        self.anchor = @min(snapshot.anchor, self.value.items.len);
        self.follow_caret = true;
        self.last_edit_group = .none;
        if (changed) self.notifyChange();
    }

    fn isCleanUtf8(text: []const u8) bool {
        var has_non_ascii = false;
        for (text) |byte| {
            if (byte < 0x20 or byte == 0x7f) return false;
            if (byte >= 0x80) has_non_ascii = true;
        }
        return !has_non_ascii or std.unicode.utf8ValidateSlice(text);
    }

    fn sanitize(self: *InputBox, text: []const u8) !std.ArrayList(u8) {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(self.allocator);
        var offset: usize = 0;
        while (offset < text.len) {
            const decoded = dom.decodeAt(text, offset);
            if (decoded.len == 0) break;
            offset += decoded.len;
            if (decoded.cp < 0x20 or decoded.cp == 0x7f) continue;
            var buffer: [4]u8 = undefined;
            const length = std.unicode.utf8Encode(decoded.cp, &buffer) catch continue;
            try result.appendSlice(self.allocator, buffer[0..length]);
        }
        return result;
    }

    fn notifyChange(self: *InputBox) void {
        if (self.on_change) |callback| callback(self.callback_context, self.value.items);
    }

    fn ensureCaretVisible(self: *InputBox, doc: *Document, width: usize) void {
        if (width == 0) return;
        const total = self.measureValue(doc, self.value.items);
        const span = self.caretSpan(doc);
        // A caret over a character keeps that character's cells. One at the
        // end (or on a zero-width codepoint) paints the block after the last
        // cell, so the window may scroll one cell past the text.
        const content = if (span.end > total) total + 1 else total;
        // `scroll_x` deliberately has no viewport when the host has not built
        // the box yet; use the current width for the ensure-only window.
        var window = ScrollWindow.init(width, content, self.scroll_x.offset);
        _ = window.ensureVisible(span.start, span.end, 0);
        self.scroll_x.setExtents(0, total);
        self.scroll_x.offset = @min(window.offset, total);
        self.syncViewStartToScroll(doc);
        if (self.scroll_x.offset < window.offset) {
            // The window starts inside a wide character. Showing the whole
            // character would put the caret past the right edge again.
            self.view_start = self.nextBoundaryAt(self.view_start);
            self.syncScrollToViewStart(doc);
        }
    }

    /// Cell span of the block caret in value coordinates. The block covers the
    /// codepoint under the caret, or the cell after the value when the caret
    /// is at its end. A zero-width codepoint has no cell, so its block goes in
    /// the cell after it.
    fn caretSpan(self: *const InputBox, doc: *Document) struct { start: usize, end: usize } {
        const start = self.measureValue(doc, self.value.items[0..self.cursor]);
        if (self.cursor >= self.value.items.len) return .{ .start = start, .end = start + 1 };
        const next = self.nextBoundaryAt(self.cursor);
        const width = self.measureValue(doc, self.value.items[self.cursor..next]);
        return .{ .start = start, .end = start + @max(width, 1) };
    }

    /// Byte caret for a visible cell offset. Tabs never reach the value (control
    /// bytes are filtered), but wide characters still need the nearest edge.
    fn caretAtCell(self: *const InputBox, doc: *Document, target: usize) usize {
        const absolute = if (self.focused) self.scroll_x.offset +| target else target;
        if (absolute == 0) return 0;
        var column: usize = 0;
        var offset: usize = 0;
        while (offset < self.value.items.len and column < absolute) {
            const next = self.nextBoundaryAt(offset);
            const width = self.measureValue(doc, self.value.items[offset..next]);
            if (absolute < column + width) {
                return if (width > 1 and absolute > column) next else offset;
            }
            column += width;
            offset = next;
        }
        return offset;
    }

    /// Byte offset at the start of the cell containing `target` (floor).
    fn boundaryAtCell(self: *const InputBox, doc: *Document, target: usize) usize {
        var column: usize = 0;
        var offset: usize = 0;
        while (offset < self.value.items.len) {
            const next = self.nextBoundaryAt(offset);
            const width = self.measureValue(doc, self.value.items[offset..next]);
            if (column + width > target) return offset;
            column += width;
            offset = next;
        }
        return self.value.items.len;
    }

    /// Trusts a directly assigned `view_start` (hosts and tests use it) and
    /// re-derives the cell window from that codepoint boundary.
    fn syncScrollToViewStart(self: *InputBox, doc: *Document) void {
        const start = self.clampBoundary(@min(self.view_start, self.value.items.len));
        self.view_start = start;
        self.scroll_x.setExtents(0, self.measureValue(doc, self.value.items));
        self.scroll_x.offset = self.measureValue(doc, self.value.items[0..start]);
    }

    fn syncViewStartToScroll(self: *InputBox, doc: *Document) void {
        const total = self.measureValue(doc, self.value.items);
        self.scroll_x.setExtents(0, total);
        self.view_start = self.boundaryAtCell(doc, self.scroll_x.offset);
        // A wide cell can make the cell offset fall inside a codepoint. Snap
        // the public offset back to the rendered boundary.
        self.scroll_x.offset = self.measureValue(doc, self.value.items[0..self.view_start]);
    }

    /// Shell-like word boundary: skip spaces, then non-spaces.
    fn previousWord(self: *const InputBox, from: usize) usize {
        var at = from;
        while (at > 0) {
            const previous = self.previousBoundary(at);
            const decoded = dom.decodeAt(self.value.items, previous);
            if (!isWordSpace(decoded.cp)) break;
            at = previous;
        }
        while (at > 0) {
            const previous = self.previousBoundary(at);
            const decoded = dom.decodeAt(self.value.items, previous);
            if (isWordSpace(decoded.cp)) break;
            at = previous;
        }
        return at;
    }

    fn nextWord(self: *const InputBox, from: usize) usize {
        const len = self.value.items.len;
        var at = @min(from, len);
        while (at < len) {
            const decoded = dom.decodeAt(self.value.items, at);
            if (!isWordSpace(decoded.cp)) break;
            at += decoded.len;
        }
        while (at < len) {
            const decoded = dom.decodeAt(self.value.items, at);
            if (isWordSpace(decoded.cp)) break;
            at += decoded.len;
        }
        return at;
    }

    fn previousBoundary(self: *const InputBox, from: usize) usize {
        if (from == 0) return 0;
        var index = from - 1;
        while (index > 0 and (self.value.items[index] & 0xc0) == 0x80) : (index -= 1) {}
        return index;
    }

    fn nextBoundary(self: *const InputBox, from: usize) usize {
        return self.nextBoundaryAt(from);
    }

    fn nextBoundaryAt(self: *const InputBox, from: usize) usize {
        if (from >= self.value.items.len) return self.value.items.len;
        const length = std.unicode.utf8ByteSequenceLength(self.value.items[from]) catch 1;
        return @min(from + length, self.value.items.len);
    }

    /// Keeps the public caret/selection/window fields inside the value after a
    /// host writes them directly.
    fn clampState(self: *InputBox) void {
        const len = self.value.items.len;
        if (self.cursor > len) self.cursor = len;
        if (self.anchor > len) self.anchor = len;
        self.view_start = self.clampBoundary(@min(self.view_start, len));
    }

    /// Snaps a byte offset to a codepoint boundary, clamping to the value end.
    fn clampBoundary(self: *const InputBox, index: usize) usize {
        const len = self.value.items.len;
        if (index >= len) return len;
        var at = index;
        while (at > 0 and (self.value.items[at] & 0xc0) == 0x80) : (at -= 1) {}
        return at;
    }

    /// The last built node, or null when the document was cleared or the node
    /// was recycled since. Never dereference `node` without this check.
    fn liveNode(self: *const InputBox) ?*Node {
        const node = self.node orelse return null;
        const doc = self.node_document orelse return null;
        if (doc.generation != self.node_generation) return null;
        if (node.recycled) return null;
        if (node.serial != self.node_serial) return null;
        return node;
    }
};

fn isWordSpace(cp: u21) bool {
    return cp == ' ' or cp == '\t';
}

fn appendText(doc: *Document, parent: *Node, text: []const u8, style: style_mod.Style) !void {
    if (text.len == 0) return;
    const node = try doc.createText(text);
    node.setStyle(style);
    _ = try parent.appendChild(node);
}

fn onKey(context: ?*anyopaque, event: *KeyEvent) void {
    const self: *InputBox = @ptrCast(@alignCast(context orelse return));
    _ = self.handleKey(event);
}

fn onMouse(context: ?*anyopaque, event: *MouseEvent) void {
    const self: *InputBox = @ptrCast(@alignCast(context orelse return));
    if (self.handleMouse(event) and event.kind == .wheel) {
        event.preventDefault();
        event.stopPropagation();
    }
}

/// Document focus is the source of truth once the host focuses the built node;
/// mirror it into the public `focused` flag so painting and key handling agree.
fn onFocus(context: ?*anyopaque, _: *FocusEvent) void {
    const self: *InputBox = @ptrCast(@alignCast(context orelse return));
    if (!self.enabled) return;
    self.focused = true;
    self.mouse_selecting = false;
    self.last_edit_group = .none;
    self.updateRootStyle();
}

fn onBlur(context: ?*anyopaque, _: *FocusEvent) void {
    const self: *InputBox = @ptrCast(@alignCast(context orelse return));
    self.focused = false;
    self.mouse_selecting = false;
    self.last_edit_group = .none;
    self.updateRootStyle();
}
