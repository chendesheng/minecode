// A terminal content widget for inline completions. Completions are anchored
// at the cursor; inline edits are anchored at their target range and render the
// removed text struck through followed by the inserted text. The document
// changes only on acceptance, through the normal editor undo stack.
//
// Terminal adaptation: the browser view builds DOM diff widgets for every
// inline-edit view kind; the terminal paints one retained row (the first line
// plus a return marker) at the target cell. The model/decision data is kept
// separate (`range`, `proposed`, `removed`) so acceptance and jump behavior
// match the upstream item.
const std = @import("std");
const ui = @import("ui");
const browser = @import("../../../browser/editorBrowser.zig");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const view_events = @import("../../../common/viewEvents.zig");

pub const GhostText = struct {
    editor: *Editor,
    mode: enum { completion, edit } = .completion,
    text: ?[]u8 = null,
    proposed: ?[]u8 = null,
    removed: ?[]u8 = null,
    anchor: Position = .{ .lineNumber = 1, .column = 1 },
    range: ?Range = null,
    jump_position: ?Position = null,
    version: u32 = 0,
    replacement_end: usize = 1,
    ghost_length: usize = 0,
    removed_length: usize = 0,
    trailing: ?[]u8 = null,
    editor_foreground: ui.Color = .{ .r = 212, .g = 212, .b = 212 },
    foreground: ui.Color = .{ .r = 128, .g = 128, .b = 128 },

    pub fn clear(self: *GhostText) void {
        if (self.text) |text| self.editor.allocator.free(text);
        self.text = null;
        if (self.proposed) |proposed| self.editor.allocator.free(proposed);
        self.proposed = null;
        if (self.removed) |removed| self.editor.allocator.free(removed);
        self.removed = null;
        if (self.trailing) |tail| self.editor.allocator.free(tail);
        self.trailing = null;
        self.mode = .completion;
        self.range = null;
        self.jump_position = null;
    }

    pub fn isVisible(self: *GhostText) bool {
        if (self.text == null or self.version != self.editor.model.getVersionId() or self.editor.read_only) return false;
        if (self.mode == .edit) return self.range != null;
        return self.editor.modelCursorPosition().equals(self.anchor) and self.editor.cursorCount() == 1 and
            self.editor.modelSelection().isEmpty();
    }

    pub fn show(self: *GhostText, range: Range, proposed: []const u8) !bool {
        const pos = self.editor.modelCursorPosition();
        if (self.editor.read_only or self.editor.cursorCount() != 1 or !self.editor.modelSelection().isEmpty()) return false;
        if (range.startLineNumber != pos.lineNumber or range.endLineNumber != pos.lineNumber or
            range.startColumn == 0 or range.startColumn > pos.column or range.endColumn < pos.column) return false;
        const line = try self.editor.model.getLineContent(pos.lineNumber);
        defer line.deinit();
        if (range.endColumn > line.items.len + 1) return false;
        const before = line.items[range.startColumn - 1 .. pos.column - 1];
        const after = line.items[pos.column - 1 .. range.endColumn - 1];
        if (!std.mem.startsWith(u8, proposed, before)) return false;
        const replacement = proposed[before.len..];
        if (std.mem.eql(u8, replacement, after)) return false;
        var common: usize = 0;
        while (common < @min(replacement.len, after.len) and
            replacement[replacement.len - common - 1] == after[after.len - common - 1]) common += 1;
        // Equal trailing bytes may begin partway through different UTF-8 characters.
        while (common > 0 and (after[after.len - common] & 0xc0) == 0x80) common -= 1;
        // Compute every owned value before clearing so a rejected completion
        // cannot discard an already visible inline edit.
        const text = try self.editor.allocator.dupe(u8, replacement);
        errdefer self.editor.allocator.free(text);
        var trailing: ?[]u8 = null;
        if (pos.column <= line.items.len) {
            trailing = try self.editor.allocator.dupe(u8, line.items[pos.column - 1 ..]);
            errdefer self.editor.allocator.free(trailing.?);
        }
        self.clear();
        self.mode = .completion;
        self.text = text;
        self.trailing = trailing;
        self.ghost_length = replacement.len - common;
        self.removed_length = after.len - common;
        self.replacement_end = range.endColumn;
        self.version = self.editor.model.getVersionId();
        self.anchor = pos;
        return true;
    }

    /// Shows an inline edit at its target range, which need not contain the
    /// cursor. The full proposal replaces `range` on acceptance.
    pub fn showEdit(self: *GhostText, range: Range, proposed: []const u8) !bool {
        if (self.editor.read_only) return false;
        const original = self.editor.model.getValueInRange(range, null) catch return false;
        defer original.deinit();
        if (std.mem.eql(u8, original.items, proposed)) return false;
        const parts = diffParts(original.items, proposed);
        const inserted = try self.editor.allocator.dupe(u8, parts.inserted);
        errdefer self.editor.allocator.free(inserted);
        const removed = try self.editor.allocator.dupe(u8, parts.removed);
        errdefer self.editor.allocator.free(removed);
        const proposal = try self.editor.allocator.dupe(u8, proposed);
        errdefer self.editor.allocator.free(proposal);
        self.clear();
        self.mode = .edit;
        self.text = inserted;
        self.removed = removed;
        self.proposed = proposal;
        self.range = range;
        self.jump_position = .{ .lineNumber = range.startLineNumber, .column = range.startColumn };
        self.version = self.editor.model.getVersionId();
        self.anchor = self.jump_position.?;
        return true;
    }

    const DiffParts = struct {
        inserted: []const u8,
        removed: []const u8,
    };

    fn diffParts(original: []const u8, proposed: []const u8) DiffParts {
        const limit = @min(original.len, proposed.len);
        var prefix: usize = 0;
        while (prefix < limit and original[prefix] == proposed[prefix]) prefix += 1;
        while (prefix > 0 and prefix < original.len and prefix < proposed.len and
            ((original[prefix] & 0xc0) == 0x80 or (proposed[prefix] & 0xc0) == 0x80)) prefix -= 1;
        const remaining = @min(original.len - prefix, proposed.len - prefix);
        var suffix: usize = 0;
        while (suffix < remaining and original[original.len - suffix - 1] == proposed[proposed.len - suffix - 1]) suffix += 1;
        while (suffix > 0 and suffix < original.len and suffix < proposed.len and
            ((original[original.len - suffix] & 0xc0) == 0x80 or (proposed[proposed.len - suffix] & 0xc0) == 0x80)) suffix -= 1;
        return .{
            .inserted = proposed[prefix .. proposed.len - suffix],
            .removed = original[prefix .. original.len - suffix],
        };
    }

    pub fn accept(self: *GhostText) !bool {
        if (!self.isVisible()) return false;
        if (self.mode == .edit) {
            const range = self.range orelse return false;
            const proposed = self.proposed orelse return false;
            try self.editor.replaceRange(range, proposed);
            self.clear();
            return true;
        }
        const p = self.anchor;
        try self.editor.replaceRange(Range.init(p.lineNumber, p.column, p.lineNumber, self.replacement_end), self.text.?);
        self.clear();
        return true;
    }

    /// Moves the cursor to the inline-edit target without accepting it.
    pub fn jump(self: *GhostText) !bool {
        if (!self.isVisible() or self.mode != .edit) return false;
        const target = self.jump_position orelse return false;
        try self.editor.setCursorPosition(target);
        _ = self.editor.revealRange(Range.init(target.lineNumber, target.column, target.lineNumber, target.column), .CenterIfOutsideViewport);
        return true;
    }

    fn get(context: *anyopaque) *GhostText {
        return @ptrCast(@alignCast(context));
    }
    fn id(_: *anyopaque) []const u8 {
        return "editor.contrib.inlineCompletions";
    }
    fn position(context: *anyopaque) ?browser.IContentWidgetPosition {
        const self = get(context);
        if (!self.isVisible()) return null;
        const anchor = if (self.mode == .edit) (self.range orelse return null).startPosition() else self.anchor;
        return .{ .position = anchor, .preference = .exact };
    }
    fn width(_: *anyopaque, cols: usize) usize {
        return cols;
    }
    fn height(_: *anyopaque) usize {
        return 1;
    }
    fn build(context: *anyopaque, doc: *ui.Document) anyerror!*ui.Node {
        const self = get(context);
        const node = try doc.createElement(.div);
        node.setStyle(.{ .color = self.foreground, .white_space = .pre, .overflow = .hidden });
        if (self.mode == .edit) {
            if (self.removed) |removed| {
                if (removed.len != 0) {
                    const span = try doc.createElement(.span);
                    span.setStyle(.{ .strikethrough = true });
                    _ = try span.appendChild(try doc.createText(firstLine(removed)));
                    _ = try node.appendChild(span);
                }
            }
            if (self.text) |text| {
                if (text.len != 0) {
                    _ = try node.appendChild(try doc.createText(firstLine(text)));
                }
            }
            const multiline = (self.removed != null and std.mem.indexOfAny(u8, self.removed.?, "\r\n") != null) or
                (self.text != null and std.mem.indexOfAny(u8, self.text.?, "\r\n") != null);
            if (multiline) _ = try node.appendChild(try doc.createText(" ↵"));
            return node;
        }
        // The TUI displays the first line. Acceptance inserts the full text.
        const ghost = self.text.?[0..self.ghost_length];
        const first = ghost[0 .. std.mem.indexOfAny(u8, ghost, "\r\n") orelse ghost.len];
        if (self.removed_length != 0) {
            const removed = try doc.createElement(.span);
            removed.setStyle(.{ .strikethrough = true });
            _ = try removed.appendChild(try doc.createText(self.trailing.?[0..self.removed_length]));
            _ = try node.appendChild(removed);
        }
        _ = try node.appendChild(try doc.createText(first));
        if (first.len != ghost.len) {
            _ = try node.appendChild(try doc.createText(" ↵"));
        } else if (self.trailing) |tail| {
            const suffix = try doc.createElement(.span);
            suffix.setStyle(.{ .color = self.editor_foreground, .white_space = .pre });
            _ = try suffix.appendChild(try doc.createText(tail[self.removed_length..]));
            _ = try node.appendChild(suffix);
        }
        return node;
    }

    fn firstLine(text: []const u8) []const u8 {
        return text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len];
    }

    fn focus(_: *anyopaque) ?*ui.Node {
        return null;
    }
    fn isFocused(_: *anyopaque) bool {
        return false;
    }
    pub fn widget(self: *GhostText) browser.IContentWidget {
        return .{ .context = self, .get_id = id, .get_position = position, .width = width, .height = height, .build = build, .focus_node = focus, .is_focused = isFocused };
    }
};
