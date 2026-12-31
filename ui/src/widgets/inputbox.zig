//! A terminal input box, single-line by default and multiline when a view
//! (the SCM commit message) opts into the editor-like mode.
//!
//! Terminal adaptation of `src/vs/base/browser/ui/inputbox/inputBox.ts`: the
//! browser input owns an `<input>` element, so the browser supplies selection,
//! clipboard, undo and horizontal scrolling. Here those are explicit: a
//! UTF-8 buffer with an anchor/cursor selection, `on_copy`/`on_paste` hooks
//! (the library never touches the system clipboard), snapshots for undo/redo,
//! and a horizontal caret-follow window that can be scrolled by the wheel or
//! dragged past the edge. The focused input positions the terminal bar cursor at
//! its insertion point after layout.
//!
//! Focus is the caller's decision: a widget sets `focused` before rebuilding
//! and focuses the node returned by `build`. Key and mouse listeners are
//! re-added on every build because the view rebuilds its document tree per
//! frame. A left click places the caret, a held-button drag selects, and a
//! horizontal wheel scrolls the visible window.
//!
//! Terminal constraints: no system clipboard (the host wires `on_copy` /
//! `on_paste`, e.g. OSC 52), no grapheme segmentation (editing and selection
//! are codepoint based), and Up/Down stay host-owned for single-line inputs.
//! Multiline inputs accept newlines, wrap at the available cell width,
//! auto-grow within `min_lines`..`max_lines`, and use Up/Down to move between
//! visual lines while a line exists in that direction. A double-click selects
//! a word and a triple-click selects the paragraph; the same word/paragraph
//! granularity extends a held-button drag. Validation messages, action bars,
//! tooltips and browser form types belong to the host or the browser layer.

const std = @import("std");
const cell = @import("../render/cell.zig");
const dom = @import("../dom/dom.zig");
const scroll = @import("scroll.zig");
const style_mod = @import("../style/style.zig");
const text_engine = @import("../text/engine.zig");

const SelectionFlash = @import("../dom/selection_flash.zig").SelectionFlash;
const selection = @import("../dom/selection.zig");
const Allocator = std.mem.Allocator;
const Color = style_mod.Color;
const Document = dom.Document;
const ScrollWindow = scroll.ScrollWindow;
const event_mod = @import("../dom/event.zig");
const CompositionEvent = event_mod.CompositionEvent;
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
    const VisualLine = struct { start: usize, end: usize };
    const max_undo = 100;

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
    /// Explicit services for inputs hosted independently of a document.
    copy_support: ?*const selection.CopySupport = null,
    flash: SelectionFlash = .{},
    flashed_range: Range = .{ .start = 0, .end = 0 },
    flash_colors: SelectionFlash.Colors = .{},
    focused: bool = false,
    /// A disabled box rejects keys, is not focusable and paints dim text.
    enabled: bool = true,
    /// Password input masks the value at the rendering boundary.
    password: bool = false,
    placeholder: []const u8 = "",
    /// Show the placeholder while the focused input is empty.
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
    /// The last built input, used for focus and pointer hit testing.
    node: ?*Node = null,
    document_generation: Document.Generation = .{},

    // Multiline mode. Upstream `SCMInputWidget` uses a wrapped
    // `CodeEditorWidget` whose height is clamped by
    // `scm.inputMinLineCount`/`scm.inputMaxLineCount`; the terminal projects
    // that editor as wrapped rows of this InputBox.
    multiline: bool = false,
    word_wrap: bool = true,
    min_lines: usize = 1,
    max_lines: usize = 10,
    /// Number of visible content rows after min/max clamping.
    content_rows: usize = 1,
    /// First visible visual row when wrapped content exceeds the height.
    scroll_y: usize = 0,
    caret_visual_row: usize = 0,
    caret_visual_col: usize = 0,

    /// Whether layout should keep the caret inside the visible window. Manual
    /// scrolling clears it; edits, caret moves and resizes re-arm it.
    follow_caret: bool = true,
    last_cursor: usize = 0,
    last_width: usize = 0,
    render_width: usize = 0,
    last_focused: bool = false,
    mouse_selecting: bool = false,
    /// The word/paragraph selected by the press and extended by a drag.
    mouse_unit: ?struct {
        granularity: selection.Granularity,
        press: usize,
        range: selection.TextRange,
    } = null,

    undo_stack: std.ArrayList(Snapshot) = .empty,
    redo_stack: std.ArrayList(Snapshot) = .empty,
    last_edit_group: EditGroup = .none,

    /// Active IME marked (preedit) text, kept on `InputBox` across rebuilds
    /// so retained-rebuild hosts preserve composition state while typing.
    composition: std.ArrayList(u8) = .empty,
    composition_sel_start: usize = 0,
    composition_sel_end: usize = 0,
    composing: bool = false,

    callback_context: ?*anyopaque = null,
    on_change: ?*const fn (context: ?*anyopaque, value: []const u8) void = null,
    /// A control may reserve modified Enter for an ancestor keybinding.
    /// Unclaimed events bubble without submitting or ending an edit group.
    accepts_enter: ?*const fn (Modifiers) bool = null,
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
        self.flash.cancel();
        self.releaseNode();
        self.clearHistory();
        self.composition.deinit(self.allocator);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.value.deinit(self.allocator);
    }

    pub fn releaseNode(self: *InputBox) void {
        if (self.currentNode()) |node| {
            const doc = node.ownerDocument();
            doc.clearTextCursor(node);
            doc.clearTextInputState(node);
            node.release();
        }
        self.node = null;
    }

    pub fn currentNode(self: *const InputBox) ?*Node {
        return if (self.node != null and self.document_generation.isCurrent()) self.node else null;
    }

    pub fn getValue(self: *const InputBox) []const u8 {
        return self.value.items;
    }

    pub fn isEmpty(self: *const InputBox) bool {
        return self.value.items.len == 0;
    }

    /// Replaces the whole value. Control characters are stripped so the value
    /// always stays on one line in single-line mode; multiline inputs keep
    /// newlines (normalizing CRLF/CR to LF). The caret moves to the end, the
    /// selection collapses and the edit history is reset. Setting the same
    /// value is a no-op: the caret, selection and history are left untouched.
    pub fn setValue(self: *InputBox, value: []const u8) !void {
        if (self.multiline and isCleanMultiline(value)) {
            if (std.mem.eql(u8, self.value.items, value)) return;
            self.clearHistory();
            try self.value.ensureTotalCapacity(self.allocator, value.len);
            self.value.clearRetainingCapacity();
            self.value.appendSliceAssumeCapacity(value);
        } else if (self.multiline) {
            var sanitized = try self.sanitizeMultiline(value);
            defer sanitized.deinit(self.allocator);
            if (std.mem.eql(u8, self.value.items, sanitized.items)) return;

            self.clearHistory();
            self.value.deinit(self.allocator);
            self.value = sanitized;
            sanitized = .empty;
        } else if (isCleanUtf8(value)) {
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
        self.flash.cancel();
        self.clearCompositionState();
        self.cursor = self.value.items.len;
        self.anchor = self.cursor;
        self.view_start = 0;
        self.scroll_x.offset = 0;
        self.scroll_y = 0;
        self.caret_visual_row = 0;
        self.caret_visual_col = 0;
        self.follow_caret = true;
        self.last_edit_group = .none;
        self.mouse_unit = null;
        self.notifyChange();
        self.refreshNode();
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
        self.refreshNode();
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
        self.refreshNode();
    }

    pub fn setEnabled(self: *InputBox, enabled: bool) void {
        if (enabled) self.enable() else self.disable();
    }

    pub fn enable(self: *InputBox) void {
        self.enabled = true;
        if (self.currentNode()) |node| node.setFocusable(true);
    }

    /// Disables the box and drops the focused flag. When the last built node
    /// is the document's active element the document is blurred too, so keys
    /// cannot leak to the editor behind the widget.
    pub fn disable(self: *InputBox) void {
        self.enabled = false;
        self.focused = false;
        self.clearCompositionState();
        self.last_edit_group = .none;
        if (self.currentNode()) |node| {
            node.setFocusable(false);
            const doc = node.ownerDocument();
            doc.clearTextCursor(node);
            doc.clearTextInputState(node);
            node.blur();
        }
    }

    /// Handles IME composition lifecycle events (`start`, `update`, `end`).
    pub fn handleComposition(self: *InputBox, event: *CompositionEvent) bool {
        if (!self.focused or !self.enabled) return false;
        self.clampState();
        switch (event.kind) {
            .start => {
                self.composing = true;
                self.composition.clearRetainingCapacity();
                self.composition_sel_start = 0;
                self.composition_sel_end = 0;
            },
            .update => {
                self.composition.clearRetainingCapacity();
                if (event.data.len > 0) {
                    self.composition.appendSlice(self.allocator, event.data) catch {};
                    self.composing = true;
                } else {
                    self.composing = false;
                }
                const comp_len = self.composition.items.len;
                self.composition_sel_start = @min(event.selected_start, comp_len);
                self.composition_sel_end = @min(@max(event.selected_end, self.composition_sel_start), comp_len);
                self.follow_caret = true;
            },
            .end => {
                self.clearCompositionState();
                if (event.data.len > 0) {
                    self.last_edit_group = .none;
                    self.insertText(event.data) catch {};
                    self.last_edit_group = .none;
                }
            },
        }
        event.stopPropagation();
        event.preventDefault();
        self.refreshNode();
        return true;
    }

    pub fn isComposing(self: *const InputBox) bool {
        return self.composing;
    }

    pub fn compositionText(self: *const InputBox) []const u8 {
        return self.composition.items;
    }

    fn clearCompositionState(self: *InputBox) void {
        self.composing = false;
        self.composition.clearRetainingCapacity();
        self.composition_sel_start = 0;
        self.composition_sel_end = 0;
    }

    /// Handles an editing key. Returns true when the input consumed it; the
    /// caller then stops the event from reaching the editor.
    pub fn handleKey(self: *InputBox, event: *KeyEvent) bool {
        if (!self.focused or !self.enabled) return false;
        self.clampState();

        if (selection.isCopyKey(event)) {
            self.copySelection();
            event.stopPropagation();
            event.preventDefault();
            return true;
        }
        var handled = true;
        switch (event.key) {
            .text => |text| {
                self.clearCompositionState();
                self.insertText(text) catch {};
            },
            .char => |ch| {
                if (event.mods.ctrl or event.mods.alt or event.mods.meta) {
                    // Like a browser input, let unused shortcuts bubble to
                    // the window. Direct calls outside DOM dispatch have no
                    // ancestor to receive them and keep the editing scope.
                    handled = self.handleChord(ch, event.mods) or event.document == null;
                } else if (ch >= 0x20 and ch != 0x7f) {
                    var buffer: [4]u8 = undefined;
                    const length = std.unicode.utf8Encode(ch, &buffer) catch 0;
                    if (length > 0) self.insertText(buffer[0..length]) catch {};
                }
            },
            .backspace => {
                if (event.mods.meta) {
                    self.deleteToLineStart() catch {};
                } else {
                    self.deleteBackward(event.mods.ctrl or event.mods.alt) catch {};
                }
            },
            .delete => {
                self.deleteForward(event.mods.ctrl or event.mods.alt) catch {};
            },
            .left => {
                if (event.mods.meta) {
                    self.moveTo(if (self.multiline) self.lineStartAt(self.cursor) else 0, event.mods.shift);
                } else {
                    self.moveHorizontal(false, event.mods.shift, event.mods.ctrl or event.mods.alt);
                }
            },
            .right => {
                if (event.mods.meta) {
                    self.moveTo(if (self.multiline) self.lineEndAt(self.cursor) else self.value.items.len, event.mods.shift);
                } else {
                    self.moveHorizontal(true, event.mods.shift, event.mods.ctrl or event.mods.alt);
                }
            },
            .up => {
                handled = if (self.multiline) self.moveVertical(false, event.mods.shift) else false;
            },
            .down => {
                handled = if (self.multiline) self.moveVertical(true, event.mods.shift) else false;
            },
            .home => self.moveTo(if (self.multiline) self.lineStartAt(self.cursor) else 0, event.mods.shift),
            .end => self.moveTo(if (self.multiline) self.lineEndAt(self.cursor) else self.value.items.len, event.mods.shift),
            .enter => {
                if (self.multiline and !(event.mods.ctrl or event.mods.alt or event.mods.meta)) {
                    self.last_edit_group = .none;
                    self.insertText("\n") catch {};
                    self.last_edit_group = .none;
                } else {
                    if (self.accepts_enter) |accepts| if (!accepts(event.mods)) return false;
                    self.last_edit_group = .none;
                    if (self.on_enter) |callback| {
                        // The callback may dispose the owning widget (and
                        // this InputBox), as the Explorer inline editor does.
                        event.stopPropagation();
                        event.preventDefault();
                        callback(self.callback_context);
                        return true;
                    } else if (self.multiline) {
                        handled = false;
                    }
                }
            },
            .escape => {
                if (self.composing) {
                    self.clearCompositionState();
                } else {
                    self.last_edit_group = .none;
                    if (self.on_escape) |callback| {
                        event.stopPropagation();
                        event.preventDefault();
                        callback(self.callback_context);
                        return true;
                    } else {
                        handled = event.document == null;
                    }
                }
            },
            .paste_start, .paste_end => {},
            else => handled = false,
        }

        if (handled) {
            event.stopPropagation();
            event.preventDefault();
            self.refreshNode();
        }
        return handled;
    }

    /// Builds the text run for a box `width` cells wide. The returned root is
    /// focusable; the caller is responsible for focusing it (the box listens
    /// for focus/blur and keeps `focused` in sync after that). A framed box
    /// spends four of those cells on its border ring and padding; a dense box
    /// uses the whole width for text.
    pub fn build(self: *InputBox, doc: *Document, width: usize) !*Node {
        self.render_width = width;
        const text_width = self.textWidth(width);
        if (self.multiline) self.updateMultilineMetrics(doc, text_width);
        const root = try doc.createElement(.input);
        root.setFocusable(self.enabled);
        self.releaseNode();
        self.node = root.retain();
        self.document_generation = doc.currentGeneration();
        try root.setStyle(self.rootStyleFor(doc, text_width));
        // A click places the caret; dragging with the button held selects.
        // The press is not canceled, so the host's press-to-focus still runs.
        // A horizontal wheel scrolls the visible window.
        try root.addEventListener(.{
            .context = self,
            .key_down = onKey,
            .composition_start = onComposition,
            .composition_update = onComposition,
            .composition_end = onComposition,
            .focus = onFocus,
            .blur = onBlur,
            .mouse_down = onMouse,
            .mouse_move = onMouse,
            .wheel = onMouse,
        });

        try self.renderContents(root, text_width);
        return root;
    }

    /// Repaints the existing input element while preserving document focus.
    pub fn render(self: *InputBox, width: usize) !void {
        self.render_width = width;
        const root = self.currentNode() orelse return;
        const text_width = self.textWidth(width);
        if (self.multiline) self.updateMultilineMetrics(root.ownerDocument(), text_width);
        root.setFocusable(self.enabled);
        try root.setStyle(self.rootStyleFor(root.ownerDocument(), text_width));
        root.clearChildren();
        try self.renderContents(root, text_width);
    }

    /// Visible row count for `value` laid out at `width` text cells. SCM's
    /// view uses this to size the editor row before building its layout;
    /// `doc` may be null before the box is mounted.
    pub fn visibleLineCount(self: *const InputBox, doc: ?*Document, width: usize) usize {
        if (!self.multiline) return 1;
        var lines = self.layoutVisualLines(self.allocator, doc, width) catch return @max(self.min_lines, 1);
        defer lines.deinit(self.allocator);
        return self.clampContentRows(lines.items.len);
    }

    /// State changed outside the host's next render call (keys, pointer
    /// selection, focus or programmatic edits). Update the retained node
    /// immediately, like a browser input's DOM update.
    fn refreshNode(self: *InputBox) void {
        const root = self.currentNode() orelse return;
        const width = if (self.render_width != 0) self.render_width else root.boundingRect().w.snap();
        if (width == 0) return;
        self.render(width) catch {};
        if (root.ownerDocument().defaultView()) |window| window.requestPresentation();
    }

    fn renderContents(self: *InputBox, root: *Node, text_width: usize) !void {
        const doc = root.ownerDocument();
        defer self.updateTextCursor(root);
        defer if (self.flash.active()) self.paintFlash();
        if (self.focused != self.last_focused) {
            self.follow_caret = true;
            self.last_edit_group = .none;
            self.last_focused = self.focused;
        }

        if (self.multiline) {
            try self.renderContentsMultiline(root, doc, text_width);
            return;
        }

        if (self.value.items.len == 0 and !(self.composing and self.composition.items.len > 0) and
            (!self.focused or !self.enabled or self.placeholder_when_focused))
        {
            try appendText(doc, root, self.placeholder, .{ .color = self.placeholder_color, .dim = true });
            self.view_start = 0;
            self.scroll_x.offset = 0;
            self.last_cursor = self.cursor;
            self.last_width = text_width;
            return;
        }

        if (!self.focused or !self.enabled) {
            self.view_start = 0;
            self.scroll_x.offset = 0;
            self.follow_caret = true;
            self.last_cursor = self.cursor;
            self.last_width = text_width;
            try self.appendValue(doc, root, self.value.items, self.baseStyle());
            return;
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
        if (self.composing and self.composition.items.len > 0) {
            const insert_start = @max(start, self.selectionStart());
            const insert_end = @min(@max(self.selectionEnd(), insert_start), len);
            if (insert_start > start) {
                try self.appendValue(doc, root, self.value.items[start..insert_start], self.baseStyle());
            }
            const comp = self.composition.items;
            const sel_s = @min(self.composition_sel_start, comp.len);
            const sel_e = @min(@max(self.composition_sel_end, sel_s), comp.len);
            const preedit_style: style_mod.Style = .{
                .color = self.color,
                .underline = true,
                .underline_style = .single,
            };
            const active_clause_style: style_mod.Style = .{
                .color = self.color,
                .underline = true,
                .underline_style = .double,
            };
            if (sel_e > sel_s) {
                if (sel_s > 0) try appendText(doc, root, comp[0..sel_s], preedit_style);
                try appendText(doc, root, comp[sel_s..sel_e], active_clause_style);
                if (sel_e < comp.len) try appendText(doc, root, comp[sel_e..], preedit_style);
            } else {
                try appendText(doc, root, comp, preedit_style);
            }
            if (insert_end < len) {
                try self.appendValue(doc, root, self.value.items[insert_end..], self.baseStyle());
            }
            return;
        }

        if (self.hasSelection()) {
            const visible_start = @max(start, self.selectionStart());
            const visible_end = @min(self.selectionEnd(), len);
            if (visible_end <= visible_start) {
                try self.appendValue(doc, root, self.value.items[start..], self.baseStyle());
                return;
            }
            if (visible_start > start) {
                try self.appendValue(doc, root, self.value.items[start..visible_start], self.baseStyle());
            }
            try self.appendValue(doc, root, self.value.items[visible_start..visible_end], self.selectionStyle());
            if (visible_end < len) {
                try self.appendValue(doc, root, self.value.items[visible_end..], self.baseStyle());
            }
            return;
        }

        try self.appendValue(doc, root, self.value.items[start..], self.baseStyle());
        return;
    }

    fn updateTextCursor(self: *const InputBox, node: *Node) void {
        const doc = node.ownerDocument();
        const active = doc.focusedElement();
        if (active != node or !self.focused or !self.enabled) {
            doc.clearTextCursor(node);
            doc.clearTextInputState(node);
            return;
        }

        const sel_start = self.selectionStart();
        const sel_end = self.selectionEnd();
        const marked: ?dom.TextInputState.ByteRange = if (self.composing and self.composition.items.len > 0)
            .{ .start = sel_start, .end = sel_start + self.composition.items.len }
        else
            null;

        if (self.multiline) {
            if (!self.hasSelection() and
                self.caret_visual_row >= self.scroll_y and
                self.caret_visual_row < self.scroll_y + self.content_rows and
                self.caret_visual_col < self.last_width)
            {
                const rel_row = self.caret_visual_row - self.scroll_y;
                doc.text_cursor = .{
                    .owner = node,
                    .row = rel_row,
                    .column = self.caret_visual_col,
                };
                const cell_w = doc.viewport.cell_width;
                const cell_h = doc.viewport.cell_height;
                const offset_x = cell_w.mulUsize(self.caret_visual_col);
                const offset_y = cell_h.mulUsize(rel_row);
                doc.setTextInputState(self.makeTextInputState(node, doc, offset_x, offset_y, cell_h, true, marked, sel_start, sel_end));
                return;
            }
            doc.clearTextCursor(node);
            doc.setTextInputState(self.makeTextInputState(node, doc, style_mod.LayoutUnit.zero, style_mod.LayoutUnit.zero, doc.viewport.cell_height, false, marked, sel_start, sel_end));
            return;
        }

        const show_caret = (!self.hasSelection() or self.composing) and self.cursor >= self.view_start;
        if (show_caret) {
            const prefix_end = if (self.composing) sel_start else self.cursor;
            const prefix = if (prefix_end >= self.view_start) self.value.items[self.view_start..prefix_end] else "";
            const comp_caret_end = if (self.composing and self.composition.items.len > 0)
                (if (self.composition_sel_end > 0) @min(self.composition_sel_end, self.composition.items.len) else self.composition.items.len)
            else
                0;
            const comp_prefix = if (comp_caret_end > 0) self.composition.items[0..comp_caret_end] else "";

            const column = self.measureValue(doc, prefix) + if (comp_prefix.len > 0) doc.measureText(comp_prefix) else 0;
            if (column < self.last_width) {
                doc.text_cursor = .{ .owner = node, .column = column };
            } else {
                doc.clearTextCursor(node);
            }

            const font = text_engine.FontDesc.fromComputed(&doc.computedStyle(node));
            const prefix_w = self.measureValueLogical(doc, font, prefix);
            const comp_w = if (comp_prefix.len > 0) doc.measureTextLogical(font, comp_prefix) else style_mod.LayoutUnit.zero;
            const line_h = if (doc.customTextEngine()) |eng| eng.fontMetrics(font).line_height else doc.viewport.cell_height;
            doc.setTextInputState(self.makeTextInputState(
                node,
                doc,
                prefix_w.add(comp_w),
                style_mod.LayoutUnit.zero,
                line_h,
                true,
                marked,
                sel_start,
                sel_end,
            ));
            return;
        }
        doc.clearTextCursor(node);
        doc.setTextInputState(self.makeTextInputState(
            node,
            doc,
            style_mod.LayoutUnit.zero,
            style_mod.LayoutUnit.zero,
            doc.viewport.cell_height,
            false,
            marked,
            sel_start,
            sel_end,
        ));
    }

    fn makeTextInputState(
        self: *const InputBox,
        node: *Node,
        doc: *const Document,
        offset_x: style_mod.LayoutUnit,
        offset_y: style_mod.LayoutUnit,
        line_h: style_mod.LayoutUnit,
        show_caret: bool,
        marked: ?dom.TextInputState.ByteRange,
        sel_start: usize,
        sel_end: usize,
    ) dom.TextInputState {
        var caret_rect: style_mod.Rect = .{};
        if (show_caret) {
            const bounds = node.boundingRect();
            if (!bounds.isEmpty()) {
                const inset = if (doc.viewport.mode == .gui)
                    self.guiLeftInset()
                else
                    doc.viewport.cell_width.mulUsize(self.textInset());
                const w = if (doc.viewport.mode == .gui)
                    style_mod.LayoutUnit.fromFloat(2.0)
                else
                    style_mod.LayoutUnit.one;
                caret_rect = .{
                    .x = bounds.x.add(inset).add(offset_x),
                    .y = bounds.y.add(offset_y),
                    .w = w,
                    .h = if (line_h.raw > 0) line_h else doc.viewport.cell_height,
                };
            }
        }
        return .{
            .owner = node,
            .caret_rect = caret_rect,
            .caret_offset_x = offset_x,
            .caret_offset_y = offset_y,
            .caret_height = line_h,
            .use_content_offset = show_caret,
            .marked_range = marked,
            .selected_range = .{ .start = sel_start, .end = sel_end },
        };
    }

    fn measureValueLogical(self: *const InputBox, doc: *const Document, font: text_engine.FontDesc, value: []const u8) style_mod.LayoutUnit {
        if (value.len == 0) return style_mod.LayoutUnit.zero;
        if (!self.password) return doc.measureTextLogical(font, value);
        var count: usize = 0;
        for (value) |byte| if (byte & 0xc0 != 0x80) {
            count += 1;
        };
        const star_w = doc.measureTextLogical(font, "*");
        return star_w.mulUsize(count);
    }

    /// Maps a pointer event inside the box to a byte caret. A press collapses
    /// the selection (Shift extends it), held-button motion extends it, and a
    /// horizontal wheel scrolls the visible window.
    pub fn handleMouse(self: *InputBox, event: *MouseEvent) bool {
        if (!self.enabled) return false;
        const root = self.currentNode() orelse return false;
        const doc = root.ownerDocument();
        if (self.multiline) return self.handleMultilineMouse(root, doc, event);

        switch (event.kind) {
            .wheel => {
                if (event.delta_x == 0) return false;
                if (self.scrollBy(doc, event.delta_x)) self.refreshNode();
                return true;
            },
            .down, .move => {
                if (event.button != .left) return false;
                const bounds = root.boundingRect();
                const left = bounds.x.snap();
                const use_gui_coords = doc.viewport.mode == .gui and event.has_client_coords;
                const content_left = if (use_gui_coords)
                    bounds.x.add(self.guiLeftInset())
                else
                    bounds.x.add(doc.viewport.cell_width.mulUsize(self.textInset()));
                // The text starts after the border and left padding.
                const local = event.x -| (left + self.textInset());

                if (event.kind == .down) {
                    self.mouse_selecting = true;
                    self.mouse_unit = null;
                    const position = if (use_gui_coords)
                        self.caretAtLogicalX(doc, root, event.logicalX().sub(content_left))
                    else
                        self.caretAtCell(doc, local);
                    if (event.mods.shift) {
                        self.cursor = position;
                    } else {
                        const granularity: ?selection.Granularity = if (event.detail >= 3)
                            .paragraph
                        else if (event.detail == 2)
                            .word
                        else
                            null;
                        if (granularity) |unit| {
                            const range = self.unitRangeAt(position, unit);
                            if (range.end > range.start) {
                                self.anchor = range.start;
                                self.cursor = range.end;
                                self.mouse_unit = .{ .granularity = unit, .press = position, .range = range };
                            } else {
                                self.anchor = position;
                                self.cursor = position;
                            }
                        } else {
                            self.anchor = position;
                            self.cursor = position;
                        }
                    }
                    self.follow_caret = true;
                    self.last_edit_group = .none;
                    self.refreshNode();
                    return true;
                }

                const past_left = if (use_gui_coords)
                    event.logicalX().raw < content_left.raw
                else
                    event.x < left;
                if (past_left) {
                    if (self.mouse_selecting) {
                        _ = self.scrollBy(doc, -1);
                        self.applyMousePosition(self.caretAtCell(doc, 0));
                        self.follow_caret = true;
                        self.refreshNode();
                    }
                    return true;
                }
                const right_edge = content_left.add(doc.viewport.cell_width.mulUsize(self.last_width));
                const past_right = if (use_gui_coords)
                    self.last_width > 0 and event.logicalX().raw >= right_edge.raw
                else
                    self.last_width > 0 and local >= self.last_width;
                if (past_right) {
                    if (self.mouse_selecting) {
                        _ = self.scrollBy(doc, 1);
                        self.applyMousePosition(self.caretAtCell(doc, self.last_width));
                        self.follow_caret = true;
                        self.refreshNode();
                    }
                    return true;
                }

                const position = if (use_gui_coords)
                    self.caretAtLogicalX(doc, root, event.logicalX().sub(content_left))
                else
                    self.caretAtCell(doc, local);
                if (self.mouse_selecting) {
                    self.applyMousePosition(position);
                } else {
                    self.anchor = position;
                    self.cursor = position;
                }
                self.follow_caret = true;
                self.refreshNode();
                return true;
            },
            else => return false,
        }
    }

    fn handleMultilineMouse(self: *InputBox, root: *Node, doc: *Document, event: *MouseEvent) bool {
        switch (event.kind) {
            .wheel => return false,
            .down, .move => {
                if (event.button != .left) return false;
                const rect = root.boundingRect();
                const left = rect.x.snap();
                const top = rect.y.snap();
                const local_x = event.x -| (left + self.textInset());
                const local_y = event.y -| top;
                var lines = self.layoutVisualLines(self.allocator, doc, self.last_width) catch return false;
                defer lines.deinit(self.allocator);
                if (lines.items.len == 0) return false;
                const visual_index = @min(self.scroll_y + local_y, lines.items.len - 1);
                const line = lines.items[visual_index];
                const position = self.cellOffsetInLine(doc, line, local_x);

                if (event.kind == .down) {
                    self.mouse_selecting = true;
                    self.mouse_unit = null;
                    if (event.mods.shift) {
                        self.cursor = position;
                    } else {
                        const granularity: ?selection.Granularity = if (event.detail >= 3)
                            .paragraph
                        else if (event.detail == 2)
                            .word
                        else
                            null;
                        if (granularity) |unit| {
                            const range = self.unitRangeAt(position, unit);
                            if (range.end > range.start) {
                                self.anchor = range.start;
                                self.cursor = range.end;
                                self.mouse_unit = .{ .granularity = unit, .press = position, .range = range };
                            } else {
                                self.anchor = position;
                                self.cursor = position;
                            }
                        } else {
                            self.anchor = position;
                            self.cursor = position;
                        }
                    }
                } else if (self.mouse_selecting) {
                    self.applyMousePosition(position);
                } else {
                    self.anchor = position;
                    self.cursor = position;
                }
                self.follow_caret = true;
                self.last_edit_group = .none;
                self.refreshNode();
                return true;
            },
            else => return false,
        }
    }

    fn renderContentsMultiline(self: *InputBox, root: *Node, doc: *Document, text_width: usize) !void {
        self.last_width = text_width;
        self.last_cursor = self.cursor;
        if (self.value.items.len == 0 and
            (!self.focused or !self.enabled or self.placeholder_when_focused))
        {
            self.content_rows = self.clampContentRows(1);
            self.scroll_y = 0;
            self.caret_visual_row = 0;
            self.caret_visual_col = 0;
            try appendText(doc, root, self.placeholder, .{ .color = self.placeholder_color, .dim = true });
            return;
        }

        self.clampState();
        var lines = try self.layoutVisualLines(self.allocator, doc, text_width);
        defer lines.deinit(self.allocator);
        self.content_rows = self.clampContentRows(lines.items.len);
        self.updateCaretVisual(doc, lines.items);

        if (self.focused and self.enabled) {
            if (self.caret_visual_row < self.scroll_y) {
                self.scroll_y = self.caret_visual_row;
            } else if (self.caret_visual_row >= self.scroll_y + self.content_rows) {
                self.scroll_y = self.caret_visual_row -| (self.content_rows - 1);
            }
        } else {
            self.scroll_y = 0;
        }
        const max_scroll = lines.items.len -| self.content_rows;
        if (self.scroll_y > max_scroll) self.scroll_y = max_scroll;

        const base = self.baseStyle();
        const selected = self.focused and self.enabled and self.hasSelection();
        const selection_start = self.selectionStart();
        const selection_end = self.selectionEnd();
        var row_index: usize = 0;
        while (row_index < self.content_rows) : (row_index += 1) {
            const visual_index = self.scroll_y + row_index;
            if (visual_index >= lines.items.len) break;
            const line = lines.items[visual_index];
            const row = try doc.createElement(.div);
            try row.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(row_index) },
                .width = .{ .cells = @floatFromInt(text_width) },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .overflow = .hidden,
                .color = self.color,
            });
            const value = self.value.items;
            if (!selected) {
                try appendText(doc, row, value[line.start..line.end], base);
            } else {
                const start = @max(line.start, selection_start);
                const end = @min(line.end, selection_end);
                if (end <= start) {
                    try appendText(doc, row, value[line.start..line.end], base);
                } else {
                    if (start > line.start) try appendText(doc, row, value[line.start..start], base);
                    try appendText(doc, row, value[start..end], self.selectionStyle());
                    if (end < line.end) try appendText(doc, row, value[end..line.end], base);
                }
            }
            _ = try root.appendChild(row);
        }
    }

    fn updateMultilineMetrics(self: *InputBox, doc: *Document, text_width: usize) void {
        var lines = self.layoutVisualLines(self.allocator, doc, text_width) catch return;
        defer lines.deinit(self.allocator);
        self.content_rows = self.clampContentRows(lines.items.len);
    }

    fn clampContentRows(self: *const InputBox, line_count: usize) usize {
        const min = std.math.clamp(self.min_lines, 1, 50);
        const max = std.math.clamp(@max(self.max_lines, min), 1, 50);
        return std.math.clamp(line_count, @min(min, max), max);
    }

    fn layoutVisualLines(self: *const InputBox, allocator: Allocator, doc: ?*Document, width: usize) !std.ArrayList(VisualLine) {
        var lines: std.ArrayList(VisualLine) = .empty;
        errdefer lines.deinit(allocator);
        const value = self.value.items;
        var line_start: usize = 0;
        while (true) {
            const line_end = std.mem.indexOfScalarPos(u8, value, line_start, '\n') orelse value.len;
            try self.appendVisualLine(allocator, &lines, doc, line_start, line_end, width);
            if (line_end >= value.len) break;
            line_start = line_end + 1;
        }
        return lines;
    }

    fn appendVisualLine(
        self: *const InputBox,
        allocator: Allocator,
        lines: *std.ArrayList(VisualLine),
        doc: ?*Document,
        start: usize,
        end: usize,
        width: usize,
    ) !void {
        if (start == end or width == 0 or !self.word_wrap) {
            try lines.append(allocator, .{ .start = start, .end = end });
            return;
        }
        const value = self.value.items;
        var pos = start;
        while (pos < end) {
            var fit = pos;
            var iter = pos;
            while (iter < end) {
                const next = nextCodepointAt(value, iter, end);
                if (self.measureSlice(doc, value[pos..next]) > width) break;
                fit = next;
                iter = next;
            }
            if (fit == pos) fit = nextCodepointAt(value, pos, end);
            if (fit < end) {
                var break_at = fit;
                var scan = pos;
                while (scan < fit) {
                    if (value[scan] == ' ' or value[scan] == '\t') {
                        const next = nextCodepointAt(value, scan, end);
                        if (next <= fit) break_at = next;
                    }
                    scan = nextCodepointAt(value, scan, fit);
                }
                if (break_at > pos) fit = break_at;
            }
            try lines.append(allocator, .{ .start = pos, .end = fit });
            pos = fit;
        }
    }

    fn measureSlice(self: *const InputBox, doc: ?*Document, text: []const u8) usize {
        if (text.len == 0) return 0;
        if (self.password) {
            var count: usize = 0;
            for (text) |byte| if (byte & 0xc0 != 0x80) {
                count += 1;
            };
            return count;
        }
        if (doc) |d| return d.measureText(text);
        var count: usize = 0;
        var offset: usize = 0;
        while (offset < text.len) {
            const decoded = dom.decodeAt(text, offset);
            if (decoded.len == 0) break;
            offset += decoded.len;
            count += 1;
        }
        return count;
    }

    fn visualLineIndex(self: *const InputBox, lines: []const VisualLine, offset: usize) usize {
        _ = self;
        var result: usize = 0;
        for (lines, 0..) |line, index| {
            if (line.start <= offset) result = index else break;
        }
        return result;
    }

    fn updateCaretVisual(self: *InputBox, doc: ?*Document, lines: []const VisualLine) void {
        if (lines.len == 0) {
            self.caret_visual_row = 0;
            self.caret_visual_col = 0;
            return;
        }
        const index = self.visualLineIndex(lines, self.cursor);
        const line = lines[index];
        const end = @min(@max(self.cursor, line.start), line.end);
        self.caret_visual_row = index;
        self.caret_visual_col = self.measureSlice(doc, self.value.items[line.start..end]);
    }

    fn cellOffsetInLine(self: *const InputBox, doc: ?*Document, line: VisualLine, target_cell: usize) usize {
        if (target_cell == 0 or line.start == line.end) return line.start;
        const value = self.value.items;
        var column: usize = 0;
        var offset = line.start;
        while (offset < line.end) {
            const next = nextCodepointAt(value, offset, line.end);
            const width = self.measureSlice(doc, value[offset..next]);
            if (target_cell < column + width) {
                return if (width > 1 and target_cell > column) next else offset;
            }
            column += width;
            offset = next;
        }
        return line.end;
    }

    fn moveVertical(self: *InputBox, down: bool, extend: bool) bool {
        const doc = if (self.currentNode()) |node| node.ownerDocument() else null;
        var lines = self.layoutVisualLines(self.allocator, doc, self.last_width) catch return false;
        defer lines.deinit(self.allocator);
        if (lines.items.len == 0) return false;
        const current_index = self.visualLineIndex(lines.items, self.cursor);
        if (down) {
            if (current_index + 1 >= lines.items.len) return false;
        } else {
            if (current_index == 0) return false;
        }
        const target_index = if (down) current_index + 1 else current_index - 1;
        const current_line = lines.items[current_index];
        const current_end = @min(@max(self.cursor, current_line.start), current_line.end);
        const column = self.measureSlice(doc, self.value.items[current_line.start..current_end]);
        const target = self.cellOffsetInLine(doc, lines.items[target_index], column);
        self.cursor = target;
        if (!extend) self.anchor = target;
        self.follow_caret = true;
        self.last_edit_group = .none;
        return true;
    }

    fn lineStartAt(self: *const InputBox, offset: usize) usize {
        const clamped = @min(offset, self.value.items.len);
        if (std.mem.lastIndexOfScalar(u8, self.value.items[0..clamped], '\n')) |newline| return newline + 1;
        return 0;
    }

    fn lineEndAt(self: *const InputBox, offset: usize) usize {
        const clamped = @min(offset, self.value.items.len);
        return std.mem.indexOfScalarPos(u8, self.value.items, clamped, '\n') orelse self.value.items.len;
    }

    fn unitRangeAt(self: *const InputBox, position: usize, granularity: selection.Granularity) selection.TextRange {
        if (self.password) return .{ .start = 0, .end = self.value.items.len };
        return selection.textUnitBounds(self.allocator, self.value.items, position, granularity) catch .{
            .start = position,
            .end = position,
        };
    }

    fn applyMousePosition(self: *InputBox, position: usize) void {
        const unit = self.mouse_unit orelse {
            self.cursor = position;
            return;
        };
        const focus = self.unitRangeAt(position, unit.granularity);
        if (position >= unit.press) {
            self.anchor = unit.range.start;
            self.cursor = @max(focus.end, unit.range.end);
        } else {
            self.anchor = unit.range.end;
            self.cursor = @min(focus.start, unit.range.start);
        }
    }

    /// Scrolls the visible window by roughly `delta_cells` cells. Positive
    /// values move the window right. Returns whether the window moved.
    pub fn scrollBy(self: *InputBox, doc: *Document, delta_cells: isize) bool {
        if (self.multiline or delta_cells == 0 or self.value.items.len == 0) return false;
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
        if (self.multiline) return false;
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

    fn guiLeftInset(self: *const InputBox) style_mod.LayoutUnit {
        // 1px border + horizontal padding (10px framed, 8px dense).
        return style_mod.LayoutUnit.fromFloat(if (self.borderless) @as(f64, 9.0) else @as(f64, 11.0));
    }

    fn backgroundFor(self: *const InputBox, focused: bool) ?Color {
        return if (focused) self.focus_background orelse self.background else self.background;
    }

    fn borderColorFor(self: *const InputBox, focused: bool) ?Color {
        return if (focused) self.focus_border_color orelse self.border_color else self.border_color;
    }

    const gui_input_bg = Color{ .r = 32, .g = 32, .b = 40 };
    const gui_input_focus_bg = Color{ .r = 28, .g = 30, .b = 38 };
    const gui_input_disabled_bg = Color{ .r = 24, .g = 24, .b = 30 };
    const gui_input_border = Color{ .r = 66, .g = 66, .b = 78 };
    const gui_input_focus_border = Color{ .r = 47, .g = 129, .b = 247 };
    const gui_dense_bg = Color{ .r = 28, .g = 28, .b = 36 };
    const gui_dense_focus_bg = Color{ .r = 34, .g = 38, .b = 50 };
    const gui_dense_border = Color{ .r = 52, .g = 52, .b = 64 };

    fn rootStyleFor(self: *const InputBox, doc: *const Document, text_width: usize) style_mod.Style {
        if (doc.viewport.mode == .gui) {
            const pad_x: f32 = if (self.borderless) 8.0 else 10.0;
            const height_px: f32 = if (self.multiline)
                @max(68.0, @as(f32, @floatFromInt(self.content_rows)) * @as(f32, @floatCast(doc.viewport.cell_height.toFloat())))
            else if (self.borderless)
                24.0
            else
                30.0;
            const bg: Color = if (!self.enabled)
                gui_input_disabled_bg
            else if (self.borderless)
                (if (self.focused) gui_dense_focus_bg else gui_dense_bg)
            else
                (if (self.focused) gui_input_focus_bg else gui_input_bg);
            const border_col: Color = if (!self.enabled)
                Color{ .r = 50, .g = 50, .b = 60 }
            else if (self.focused)
                gui_input_focus_border
            else if (self.borderless)
                gui_dense_border
            else
                gui_input_border;
            const fg: Color = if (self.enabled)
                self.color orelse Color{ .r = 236, .g = 236, .b = 244 }
            else
                Color{ .r = 124, .g = 124, .b = 138 };
            return .{
                .display = if (self.multiline) .block else .flex,
                .align_items = if (self.multiline) null else .center,
                .height = .{ .px = height_px },
                .padding = if (self.multiline)
                    .{ .top = 8, .right = pad_x, .bottom = 8, .left = pad_x, .unit = .px }
                else
                    .{ .top = 0, .right = pad_x, .bottom = 0, .left = pad_x, .unit = .px },
                .border = style_mod.EdgeDecl.allPx(1),
                .border_style = .rounded,
                .border_color = border_col,
                .border_radius = style_mod.CornerRadiiDecl.all(if (self.borderless) 5 else 6),
                .overflow = .hidden,
                .color = fg,
                .background = bg,
                .font_family = .system_ui,
                .font_size = if (self.borderless) 12.5 else 13.5,
                .white_space = .pre,
                .dim = !self.enabled,
                .pointer = if (self.enabled) .text else .default,
            };
        }
        return self.rootStyle(text_width);
    }

    fn rootStyle(self: *const InputBox, text_width: usize) style_mod.Style {
        var style: style_mod.Style = .{
            // The single terminal node stands in for upstream's
            // `.monaco-inputbox` wrapper: it stays in normal flow and fills
            // its host's content box.
            .display = .block,
            .width = if (self.borderless) null else .{ .cells = @floatFromInt(text_width) },
            .height = .{ .cells = @floatFromInt(if (self.multiline) self.content_rows else 1) },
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
        const node = self.currentNode() orelse return;
        const doc = node.ownerDocument();
        var style = node.style();
        if (doc.viewport.mode == .gui) {
            style.background = if (!self.enabled)
                gui_input_disabled_bg
            else if (self.borderless)
                (if (self.focused) gui_dense_focus_bg else gui_dense_bg)
            else
                (if (self.focused) gui_input_focus_bg else gui_input_bg);
            style.border_color = if (!self.enabled)
                Color{ .r = 50, .g = 50, .b = 60 }
            else if (self.focused)
                gui_input_focus_border
            else if (self.borderless)
                gui_dense_border
            else
                gui_input_border;
            node.setStyle(style) catch {};
            return;
        }
        if (self.focused) {
            if (self.focus_background) |color| style.background = color;
        } else if (self.background) |color| {
            style.background = color;
        } else if (self.focus_background != null) {
            style.background = null;
        }
        if (!self.borderless) style.border_color = self.borderColorFor(self.focused);
        node.setStyle(style) catch {};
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

    fn handleChord(self: *InputBox, ch: u21, mods: Modifiers) bool {
        if (!(mods.ctrl or mods.meta) or mods.alt) return false;
        switch (ch) {
            'a', 'A' => self.select(null),
            'x', 'X' => self.cutSelection() catch {},
            'v', 'V' => self.pasteClipboard() catch {},
            'z', 'Z' => if (mods.shift) self.redo() else self.undo(),
            'y', 'Y' => self.redo(),
            else => return false,
        }
        return true;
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
        if (self.password or !self.hasSelection()) return;
        const range = self.getSelection() orelse return;
        const value = self.value.items[range.start..range.end];
        const doc = if (self.currentNode()) |node| node.ownerDocument() else null;
        const support: *const selection.CopySupport = self.copy_support orelse if (doc) |d| d.copy_support else &.{};
        if (self.on_copy) |callback| {
            callback(self.callback_context, value);
        } else {
            const clipboard = (if (doc) |d| d.selection_clipboard else null) orelse support.clipboard orelse return;
            clipboard.write(clipboard.context, value) catch return;
        }
        if (support.feedback) |feedback| {
            self.flashed_range = range;
            self.flash_colors = feedback.colors;
            self.flash.start(feedback.host, .{ .context = self, .notify = flashChanged });
        }
    }

    fn flashChanged(context: *anyopaque) void {
        const self: *InputBox = @ptrCast(@alignCast(context));
        self.paintFlash();
    }

    fn paintFlash(self: *InputBox) void {
        const node = self.currentNode() orelse return;
        const range = self.flashed_range;
        if (self.multiline or !self.flash.active() or range.end <= self.view_start or range.end > self.value.items.len) {
            node.setTextFlash(null);
            return;
        }
        const doc = node.ownerDocument();
        const value = self.value.items;
        node.setTextFlash(.{
            .range = .{
                .start = self.textInset() + self.measureValue(doc, value[self.view_start..@max(self.view_start, range.start)]),
                .end = self.textInset() + self.measureValue(doc, value[self.view_start..range.end]),
            },
            .background = self.flash_colors.background,
            .foreground = self.flash_colors.foreground,
        });
    }

    fn cutSelection(self: *InputBox) !void {
        if (self.password) return;
        if (!self.hasSelection()) return;
        const start = self.selectionStart();
        const end = self.selectionEnd();
        const slice = self.value.items[start..end];
        if (self.on_copy) |callback| {
            callback(self.callback_context, slice);
        } else {
            const doc = if (self.currentNode()) |node| node.ownerDocument() else null;
            const support: *const selection.CopySupport = self.copy_support orelse if (doc) |d| d.copy_support else &.{};
            const clipboard = (if (doc) |d| d.selection_clipboard else null) orelse support.clipboard orelse return;
            clipboard.write(clipboard.context, slice) catch return;
        }
        self.last_edit_group = .none;
        _ = try self.applyEdit(.delete, start, end, "");
        self.last_edit_group = .none;
    }

    fn pasteClipboard(self: *InputBox) !void {
        if (self.on_paste) |callback| {
            const text = callback(self.callback_context) orelse return;
            self.last_edit_group = .none;
            try self.insertText(text);
            self.last_edit_group = .none;
            return;
        }
        const doc = if (self.currentNode()) |node| node.ownerDocument() else null;
        const support: *const selection.CopySupport = self.copy_support orelse if (doc) |d| d.copy_support else &.{};
        const clipboard = (if (doc) |d| d.selection_clipboard else null) orelse support.clipboard orelse return;
        const read_fn = clipboard.read orelse return;
        const owned = (read_fn(clipboard.context, self.allocator) catch return) orelse return;
        defer self.allocator.free(owned);
        self.last_edit_group = .none;
        try self.insertText(owned);
        self.last_edit_group = .none;
    }

    fn deleteToLineStart(self: *InputBox) !void {
        const len = self.value.items.len;
        if (self.cursor > len) self.cursor = len;
        const start = self.selectionStart();
        const end = self.selectionEnd();
        if (start != end) {
            _ = try self.applyEdit(.delete, start, end, "");
            return;
        }
        const line_start = if (self.multiline) self.lineStartAt(self.cursor) else 0;
        if (self.cursor <= line_start) return;
        _ = try self.applyEdit(.delete, line_start, self.cursor, "");
    }

    fn insertText(self: *InputBox, text: []const u8) !void {
        if (text.len == 0) return;
        const clean = if (self.multiline) isCleanMultiline(text) else isCleanUtf8(text);
        if (clean) {
            _ = try self.applyEdit(
                .insert,
                self.selectionStart(),
                self.selectionEnd(),
                text,
            );
            return;
        }
        var filtered = if (self.multiline) try self.sanitizeMultiline(text) else try self.sanitize(text);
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
        self.flash.cancel();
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
        self.flash.cancel();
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

    fn isCleanMultiline(text: []const u8) bool {
        var has_non_ascii = false;
        for (text) |byte| {
            if (byte == '\r' or byte == 0x7f) return false;
            if (byte < 0x20 and byte != '\n' and byte != '\t') return false;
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

    fn sanitizeMultiline(self: *InputBox, text: []const u8) !std.ArrayList(u8) {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(self.allocator);
        var offset: usize = 0;
        while (offset < text.len) {
            const decoded = dom.decodeAt(text, offset);
            if (decoded.len == 0) break;
            offset += decoded.len;
            if (decoded.cp == '\r') {
                if (offset < text.len and text[offset] == '\n') offset += 1;
                try result.append(self.allocator, '\n');
                continue;
            }
            if (decoded.cp < 0x20 and decoded.cp != '\n' and decoded.cp != '\t') continue;
            if (decoded.cp == 0x7f) continue;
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
        const caret = self.measureValue(doc, self.value.items[0..self.cursor]);
        // `scroll_x` deliberately has no viewport when the host has not built
        // the box yet; use the current width for the ensure-only window.
        var window = ScrollWindow.init(width, total + 1, self.scroll_x.offset);
        _ = window.ensureVisible(caret, caret + 1, 0);
        self.scroll_x.setExtents(0, total);
        self.scroll_x.offset = @min(window.offset, total);
        self.syncViewStartToScroll(doc);
        if (self.scroll_x.offset < window.offset) {
            // The window starts inside a wide character. Showing the whole
            // character would put the caret past the right edge again.
            self.view_start = self.nextBoundaryAt(self.view_start);
            self.syncScrollToViewStart(doc);
        }
        // Several byte boundaries can share the first visible column.
        self.view_start = @min(self.view_start, self.cursor);
    }

    fn caretAtLogicalX(self: *const InputBox, doc: *Document, root: *const Node, local_x: style_mod.LayoutUnit) usize {
        if (local_x.raw <= 0) return if (self.focused) self.view_start else 0;
        const start = if (self.focused) self.view_start else 0;
        const visible = self.value.items[start..];
        if (visible.len == 0) return start;
        const font = text_engine.FontDesc.fromComputed(&doc.computedStyle(root));
        if (self.password) {
            const star_w = doc.measureTextLogical(font, "*");
            if (star_w.raw <= 0) return start;
            const target_cells: usize = @intCast(@max(0, local_x.div(star_w).round()));
            return self.caretAtCell(doc, target_cells);
        }
        const rel = doc.textEngine().byteIndexForX(font, visible, local_x);
        return self.clampBoundary(start + rel);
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
};

fn isWordSpace(cp: u21) bool {
    return cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r';
}

fn nextCodepointAt(text: []const u8, index: usize, limit: usize) usize {
    if (index >= limit) return limit;
    const length = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
    return @min(index + length, limit);
}

fn appendText(doc: *Document, parent: *Node, text: []const u8, style: style_mod.Style) !void {
    if (text.len == 0) return;
    const node = try doc.createText(text);
    try node.setStyle(style);
    _ = try parent.appendChild(node);
}

fn onKey(context: ?*anyopaque, event: *KeyEvent) void {
    const self: *InputBox = @ptrCast(@alignCast(context orelse return));
    _ = self.handleKey(event);
}

fn onComposition(context: ?*anyopaque, event: *CompositionEvent) void {
    const self: *InputBox = @ptrCast(@alignCast(context orelse return));
    _ = self.handleComposition(event);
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
fn onFocus(context: ?*anyopaque, event: *FocusEvent) void {
    const self: *InputBox = @ptrCast(@alignCast(context orelse return));
    if (!self.enabled) return;
    self.focused = true;
    if (event.target) |node| self.updateTextCursor(node);
    self.mouse_selecting = false;
    self.last_edit_group = .none;
    self.updateRootStyle();
}

fn onBlur(context: ?*anyopaque, event: *FocusEvent) void {
    const self: *InputBox = @ptrCast(@alignCast(context orelse return));
    self.focused = false;
    self.clearCompositionState();
    if (event.target) |node| {
        const doc = node.ownerDocument();
        doc.clearTextCursor(node);
        doc.clearTextInputState(node);
    }
    self.mouse_selecting = false;
    self.mouse_unit = null;
    self.last_edit_group = .none;
    self.updateRootStyle();
}
