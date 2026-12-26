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
const ArrayList = std.ArrayList;
const browser = @import("../../../browser/editorBrowser.zig");
const tokenization = @import("../../../common/tokenizationRegistry.zig");
const OffsetRange = @import("../../../common/core/ranges/offsetRange.zig").OffsetRange;
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const view_events = @import("../../../common/viewEvents.zig");
const model_types = @import("../../../common/model.zig");
const inline_alt = @import("model/inlineSuggestAlternativeAction.zig");
const ViewZones = @import("../../../browser/viewParts/viewZones/viewZones.zig").ViewZones;
const RenderInfo = @import("../../../browser/editorBrowser.zig").IViewZone.RenderInfo;
const editor_view = @import("../../../browser/widget/codeEditor/terminalEditorView.zig");

const TokenLine = struct {
    tokens: []model_types.InjectedTextToken = &.{},
};

pub const GhostText = struct {
    editor: *Editor,
    mode: enum { completion, edit } = .completion,
    text: ?[]u8 = null,
    proposed: ?[]u8 = null,
    removed: ?[]u8 = null,
    alternative_action: ?inline_alt.InlineSuggestAlternativeAction = null,
    anchor: Position = .{ .lineNumber = 1, .column = 1 },
    range: ?Range = null,
    jump_position: ?Position = null,
    version: u32 = 0,
    replacement_end: usize = 1,
    ghost_length: usize = 0,
    removed_length: usize = 0,
    trailing: ?[]u8 = null,
    decoration_ids: []u64 = &.{},
    decoration_options: [2]?*model_types.ModelDecorationOptions = .{ null, null },
    has_additional_lines: bool = false,
    zones: ?*ViewZones = null,
    zone_id: ?[]const u8 = null,
    additional_lines: ?[]u8 = null,
    injected_tokens: ?[]model_types.InjectedTextToken = null,
    additional_token_lines: []TokenLine = &.{},
    editor_foreground: ui.Color = .{ .r = 212, .g = 212, .b = 212 },
    editor_background: ui.Color = .{ .r = 30, .g = 30, .b = 30 },
    foreground: ui.Color = .{ .r = 128, .g = 128, .b = 128 },
    background: ?ui.Color = null,
    removed_background: ?ui.Color = null,

    /// Removes the injected text, hidden-range decorations and view zone
    /// without releasing the proposal or resetting the mode. Acceptance uses
    /// this before editing so the synchronous cursor reveal sees the accepted
    /// line rather than both the injected ghost and the inserted text.
    fn clearDecorations(self: *GhostText) void {
        self.removeZone();
        if (self.additional_lines) |lines| self.editor.allocator.free(lines);
        self.additional_lines = null;
        if (self.decoration_ids.len > 0 and self.editor.hasModel()) {
            const removed = self.editor.model.deltaDecorations(self.decoration_ids, &.{}, 0) catch &.{};
            self.editor.model.getAllocator().free(removed);
        }
        self.editor.model.getAllocator().free(self.decoration_ids);
        self.decoration_ids = &.{};
        for (&self.decoration_options) |*option| {
            if (option.*) |value| self.editor.allocator.destroy(value);
            option.* = null;
        }
        self.clearTokenData();
        self.has_additional_lines = false;
    }

    fn clearTokenData(self: *GhostText) void {
        if (self.injected_tokens) |tokens| {
            if (tokens.len > 0) self.editor.allocator.free(tokens);
        }
        self.injected_tokens = null;
        for (self.additional_token_lines) |line| {
            if (line.tokens.len > 0) self.editor.allocator.free(line.tokens);
        }
        if (self.additional_token_lines.len > 0) self.editor.allocator.free(self.additional_token_lines);
        self.additional_token_lines = &.{};
    }

    pub fn clear(self: *GhostText) void {
        self.clearDecorations();
        if (self.text) |text| self.editor.allocator.free(text);
        self.text = null;
        if (self.proposed) |proposed| self.editor.allocator.free(proposed);
        self.proposed = null;
        if (self.removed) |removed| self.editor.allocator.free(removed);
        self.removed = null;
        if (self.trailing) |tail| self.editor.allocator.free(tail);
        self.trailing = null;
        if (self.alternative_action) |action| action.deinit(self.editor.allocator);
        self.alternative_action = null;
        self.mode = .completion;
        self.range = null;
        self.jump_position = null;
    }

    /// Stores the item's alternative accept action for inline edits. The
    /// action is owned by the ghost text and released with `clear()`.
    pub fn setAlternativeAction(self: *GhostText, action: ?inline_alt.InlineSuggestAlternativeAction) !void {
        if (self.alternative_action) |old| old.deinit(self.editor.allocator);
        self.alternative_action = null;
        if (action) |value| self.alternative_action = try value.clone(self.editor.allocator);
    }

    pub fn alternativeAction(self: *const GhostText) ?inline_alt.InlineSuggestAlternativeAction {
        return self.alternative_action;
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
        self.installDecorations(pos, text, after, common);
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

    /// Single-line ghost text is injected after the cursor, like upstream's
    /// `ghost-text-decoration`; the original characters it replaces are hidden.
    /// Multi-line text keeps the one-line terminal overlay with a ↵ marker.
    fn installDecorations(self: *GhostText, pos: Position, replacement: []const u8, after: []const u8, common: usize) void {
        if (replacement.len == 0) return;
        const allocator = self.editor.allocator;
        const ghost = replacement[0 .. replacement.len - common];
        const first_end = std.mem.indexOfAny(u8, ghost, "\r\n") orelse ghost.len;
        const injected_text = ghost[0..first_end];
        const has_additional_lines = first_end < ghost.len;

        var additional_lines: ?[]u8 = null;
        var additional_owned = false;
        if (has_additional_lines) {
            const rest = ghost[first_end..];
            const trimmed = std.mem.trimStart(u8, rest, "\r\n");
            additional_lines = allocator.dupe(u8, trimmed) catch null;
            additional_owned = additional_lines != null;
        }
        defer if (additional_owned) allocator.free(additional_lines.?);

        // Tokenize the proposed line(s) with the editor's language support so
        // injected ghost text carries real token metadata.
        self.tokenizeGhost(pos, injected_text, additional_lines);
        var tokens_owned = true;
        defer if (tokens_owned) self.clearTokenData();

        var decorations: [2]model_types.ModelDeltaDecoration = undefined;
        var count: usize = 0;
        const hidden_end = after.len -| common;
        if (hidden_end > 0) {
            const options = allocator.create(model_types.ModelDecorationOptions) catch return;
            options.* = model_types.ModelDecorationOptions.init("ghost-text-hidden", .NeverGrowsWhenTypingAtEdges);
            options.className = "ghost-text-hidden";
            self.decoration_options[count] = options;
            decorations[count] = .{
                .range = Range.init(pos.lineNumber, pos.column, pos.lineNumber, pos.column + hidden_end),
                .options = options,
            };
            count += 1;
        }
        if (injected_text.len > 0) {
            const options = allocator.create(model_types.ModelDecorationOptions) catch return;
            options.* = model_types.ModelDecorationOptions.init("ghost-text-decoration", .NeverGrowsWhenTypingAtEdges);
            options.showIfCollapsed = true;
            options.collapseOnReplaceEdit = true;
            options.after = model_types.InjectedTextOptions{
                .content = injected_text,
                .tokens = self.injected_tokens,
                .inlineClassName = if (self.injected_tokens != null) "ghost-text-decoration syntax-highlighted" else "ghost-text-decoration",
                .inlineClassNameAffectsLetterSpacing = false,
                .attachedData = null,
                .cursorStops = .Left,
            };
            self.decoration_options[count] = options;
            decorations[count] = .{
                .range = Range.init(pos.lineNumber, pos.column, pos.lineNumber, pos.column),
                .options = options,
            };
            count += 1;
        }
        if (count == 0) return;
        const ids = self.editor.model.deltaDecorations(&.{}, decorations[0..count], 0) catch return;
        self.decoration_ids = ids;
        if (has_additional_lines) {
            self.has_additional_lines = true;
            self.additional_lines = additional_lines;
            additional_owned = false;
            self.installZone(pos.lineNumber);
        }
        tokens_owned = false;
    }

    fn tokenizeGhost(self: *GhostText, pos: Position, injected_text: []const u8, additional_lines: ?[]const u8) void {
        self.tokenizeGhostInner(pos, injected_text, additional_lines) catch {
            self.clearTokenData();
        };
    }

    fn tokenizeGhostInner(self: *GhostText, pos: Position, injected_text: []const u8, additional_lines: ?[]const u8) !void {
        if (!self.editor.contribution_options.inline_suggest_syntax_highlighting_enabled) return;
        if (injected_text.len == 0 and (additional_lines == null or additional_lines.?.len == 0)) return;
        const allocator = self.editor.allocator;
        const model = self.editor.model;
        const line = try model.getLineContent(pos.lineNumber);
        defer line.deinit();

        const line_prefix_end = @min(pos.column - 1, line.items.len);
        var lines: ArrayList([]const u8) = .empty;
        defer lines.deinit(allocator);

        var proposed_first: ArrayList(u8) = .empty;
        defer proposed_first.deinit(allocator);
        try proposed_first.appendSlice(allocator, line.items[0..line_prefix_end]);
        try proposed_first.appendSlice(allocator, injected_text);
        try proposed_first.appendSlice(allocator, line.items[line_prefix_end..]);
        try lines.append(allocator, proposed_first.items);

        var extra_parts: ArrayList([]const u8) = .empty;
        defer extra_parts.deinit(allocator);
        if (additional_lines) |rest| {
            var iterator = std.mem.splitScalar(u8, rest, '\n');
            while (iterator.next()) |part| {
                try extra_parts.append(allocator, part);
                try lines.append(allocator, part);
            }
        }

        var tokenized = (model.tokenizeLinesAt(pos.lineNumber, lines.items) catch null) orelse return;
        defer {
            for (tokenized.items) |*line_tokens| line_tokens.deinit();
            tokenized.deinit(self.editor.model.getAllocator());
        }
        if (tokenized.items.len == 0) return;

        if (injected_text.len > 0) {
            const start = @min(line_prefix_end, tokenized.items[0].getLineContent().len);
            const end = @min(start + injected_text.len, tokenized.items[0].getLineContent().len);
            var token_array = try tokenized.items[0].getTokensInRange(OffsetRange.init(start, end));
            defer token_array.deinit();
            self.injected_tokens = try convertTokens(allocator, &token_array);
        }

        if (extra_parts.items.len > 0) {
            const out = try allocator.alloc(TokenLine, extra_parts.items.len);
            for (out) |*entry| entry.* = .{};
            var initialized: usize = 0;
            errdefer {
                for (out[0..initialized]) |entry| if (entry.tokens.len > 0) allocator.free(entry.tokens);
                allocator.free(out);
            }
            for (extra_parts.items, 0..) |part, index| {
                const token_line_index = index + 1;
                if (token_line_index >= tokenized.items.len) break;
                const token_line = &tokenized.items[token_line_index];
                const content_len = token_line.getLineContent().len;
                var token_array = try token_line.getTokensInRange(OffsetRange.init(0, @min(part.len, content_len)));
                defer token_array.deinit();
                out[index].tokens = try convertTokens(allocator, &token_array);
                initialized += 1;
            }
            self.additional_token_lines = out;
        }
    }

    fn convertTokens(allocator: std.mem.Allocator, token_array: *const @import("../../../common/tokens/lineTokens.zig").TokenArray) ![]model_types.InjectedTextToken {
        const items = token_array._tokenInfo.items;
        if (items.len == 0) return &.{};
        const result = try allocator.alloc(model_types.InjectedTextToken, items.len);
        for (items, result) |info, *out| {
            out.* = .{ .length = info.length, .metadata = info.metadata };
        }
        return result;
    }

    fn tokenColorFor(foreground: u9) ?ui.Color {
        if (tokenization.TokenizationRegistry.instance.getColorForToken(foreground)) |value| {
            return .{ .r = value.r, .g = value.g, .b = value.b };
        }
        const rgb = switch (foreground) {
            5 => [3]u8{ 106, 153, 85 },
            6 => [3]u8{ 206, 145, 120 },
            7 => [3]u8{ 209, 105, 105 },
            8 => [3]u8{ 197, 134, 192 },
            9 => [3]u8{ 181, 206, 168 },
            10 => [3]u8{ 220, 220, 170 },
            11 => [3]u8{ 78, 201, 176 },
            12 => [3]u8{ 156, 220, 254 },
            else => return null,
        };
        return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
    }

    fn tokenRunStyle(self: *const GhostText, metadata: @import("../../../common/encodedTokenAttributes.zig").TokenMetadata) ui.Style {
        const base = tokenColorFor(metadata.foreground) orelse self.editor_foreground;
        const background = self.background orelse self.editor_background;
        return .{
            .color = @import("../../../common/editorTheme.zig").blendOver(base, background, 0.7),
            .italic = true,
            .bold = metadata.fontStyle.bold,
            .underline = metadata.fontStyle.underline,
            .strikethrough = metadata.fontStyle.strikethrough,
        };
    }

    fn removeZone(self: *GhostText) void {
        const zone_id = self.zone_id orelse return;
        self.zone_id = null;
        const zones = self.zones orelse return;
        const State = struct {
            id: []const u8,
            fn remove(state: *@This(), accessor: @import("../../../browser/editorBrowser.zig").IViewZoneChangeAccessor) anyerror!void {
                try accessor.removeZone(state.id);
            }
        };
        var state = State{ .id = zone_id };
        _ = zones.changeViewZones(&state, State.remove) catch {};
    }

    fn installZone(self: *GhostText, after_line: usize) void {
        const zones = self.zones orelse return;
        const lines = self.additional_lines orelse return;
        if (lines.len == 0) return;
        var line_count: usize = 1;
        for (lines) |byte| if (byte == '\n') {
            line_count += 1;
        };
        const State = struct {
            owner: *GhostText,
            after_line: usize,
            height: usize,
            fn add(state: *@This(), accessor: @import("../../../browser/editorBrowser.zig").IViewZoneChangeAccessor) anyerror!void {
                state.owner.zone_id = try accessor.addZone(.{
                    .after_line_number = state.after_line,
                    .height_in_lines = state.height,
                    .context = state.owner,
                    .build = buildZone,
                    .suppress_mouse_down = true,
                });
            }
        };
        var state = State{ .owner = self, .after_line = after_line, .height = line_count };
        _ = zones.changeViewZones(&state, State.add) catch {};
    }

    fn buildZone(context: ?*anyopaque, doc: *ui.Document, info: RenderInfo) anyerror!*ui.Node {
        const self: *GhostText = @ptrCast(@alignCast(context.?));
        const node = try doc.createElement(.div);
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .cells = @floatFromInt(info.width) },
            .height = .{ .cells = @floatFromInt(info.height) },
            .white_space = .pre,
            .overflow = .hidden,
            .background = self.background,
        });
        const lines = self.additional_lines orelse return node;
        var iterator = std.mem.splitScalar(u8, lines, '\n');
        var index: usize = 0;
        while (iterator.next()) |text| : (index += 1) {
            const row = try doc.createElement(.div);
            try row.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatFromInt(index) },
                .width = .{ .cells = @floatFromInt(info.width) },
                .height = .{ .cells = 1 },
                .white_space = .pre,
                .color = self.foreground,
                .italic = true,
            });
            if (index < self.additional_token_lines.len) {
                const token_line = self.additional_token_lines[index];
                if (token_line.tokens.len > 0) {
                    var byte_offset: usize = 0;
                    for (token_line.tokens) |token| {
                        const remaining = text.len -| byte_offset;
                        const length = @min(token.length, remaining);
                        if (length == 0) continue;
                        const span = try doc.createElement(.span);
                        try span.setStyle(self.tokenRunStyle(token.metadata));
                        _ = try span.appendChild(try doc.createText(text[byte_offset .. byte_offset + length]));
                        _ = try row.appendChild(span);
                        byte_offset += length;
                    }
                    if (byte_offset < text.len) _ = try row.appendChild(try doc.createText(text[byte_offset..]));
                } else {
                    _ = try row.appendChild(try doc.createText(text));
                }
            } else {
                _ = try row.appendChild(try doc.createText(text));
            }
            _ = try node.appendChild(row);
        }
        return node;
    }

    pub fn accept(self: *GhostText) !bool {
        if (!self.isVisible()) return false;
        if (self.mode == .edit) {
            const range = self.range orelse return false;
            const proposed = self.proposed orelse return false;
            self.clearDecorations();
            errdefer self.clear();
            try self.editor.replaceRange(range, proposed);
            self.clear();
            return true;
        }
        const p = self.anchor;
        const text = self.text orelse return false;
        self.clearDecorations();
        errdefer self.clear();
        try self.editor.replaceRange(Range.init(p.lineNumber, p.column, p.lineNumber, self.replacement_end), text);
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
        if (self.mode == .edit) {
            const anchor = (self.range orelse return null).startPosition();
            return .{ .position = anchor, .preference = &.{.exact} };
        }
        // Completion ghost text is injected into the line (and a view zone for
        // multi-line text); only inline edits use the target-range widget.
        return null;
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
        try node.setStyle(.{ .color = self.foreground, .background = self.background, .white_space = .pre, .overflow = .hidden });
        if (self.mode == .edit) {
            if (self.removed) |removed| {
                if (removed.len != 0) {
                    const span = try doc.createElement(.span);
                    try span.setStyle(.{ .strikethrough = true });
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
            try removed.setStyle(.{ .strikethrough = true, .background = self.removed_background });
            _ = try removed.appendChild(try doc.createText(self.trailing.?[0..self.removed_length]));
            _ = try node.appendChild(removed);
        }
        _ = try node.appendChild(try doc.createText(first));
        if (first.len != ghost.len) {
            _ = try node.appendChild(try doc.createText(" ↵"));
        } else if (self.trailing) |tail| {
            const suffix = try doc.createElement(.span);
            try suffix.setStyle(.{ .color = self.editor_foreground, .white_space = .pre });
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

    pub fn interface(self: *GhostText) editor_view.IGhostText {
        const Adapter = struct {
            fn contentWidget(context: *anyopaque) browser.IContentWidget {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.widget();
            }
            fn isVisible(context: *anyopaque) bool {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.isVisible();
            }
            fn mode(context: *anyopaque) editor_view.IGhostText.Mode {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return if (s.mode == .edit) .edit else .completion;
            }
            fn range(context: *anyopaque) ?Range {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.range;
            }
            fn jump(context: *anyopaque) anyerror!bool {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.jump();
            }
            fn jumpPosition(context: *anyopaque) ?Position {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.jump_position;
            }
            fn setJumpPosition(context: *anyopaque, value: ?Position) void {
                const s: *GhostText = @ptrCast(@alignCast(context));
                s.jump_position = value;
            }
            fn setAlternativeAction(context: *anyopaque, action: ?*const anyopaque) anyerror!void {
                const s: *GhostText = @ptrCast(@alignCast(context));
                const typed: ?inline_alt.InlineSuggestAlternativeAction = if (action) |handle| @as(*const inline_alt.InlineSuggestAlternativeAction, @ptrCast(@alignCast(handle))).* else null;
                try s.setAlternativeAction(typed);
            }
            fn hasAlternativeAction(context: *anyopaque) bool {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.alternative_action != null;
            }
            fn text(context: *anyopaque) ?[]const u8 {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.text;
            }
            fn clear(context: *anyopaque) void {
                const s: *GhostText = @ptrCast(@alignCast(context));
                s.clear();
            }
            fn show(context: *anyopaque, target: Range, proposed: []const u8) anyerror!bool {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.show(target, proposed);
            }
            fn showEdit(context: *anyopaque, target: Range, proposed: []const u8) anyerror!bool {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.showEdit(target, proposed);
            }
            fn accept(context: *anyopaque) anyerror!bool {
                const s: *GhostText = @ptrCast(@alignCast(context));
                return s.accept();
            }
        };
        return .{ .context = self, .vtable = &.{
            .widget = Adapter.contentWidget,
            .is_visible = Adapter.isVisible,
            .mode = Adapter.mode,
            .range = Adapter.range,
            .jump = Adapter.jump,
            .jump_position = Adapter.jumpPosition,
            .set_jump_position = Adapter.setJumpPosition,
            .set_alternative_action = Adapter.setAlternativeAction,
            .has_alternative_action = Adapter.hasAlternativeAction,
            .text = Adapter.text,
            .clear = Adapter.clear,
            .show = Adapter.show,
            .show_edit = Adapter.showEdit,
            .accept = Adapter.accept,
        } };
    }
};

pub fn EditorTests(comptime editor_factory: type) type {
    return struct {
        test "GhostText: injected decoration retains owned text after caller proposal is freed" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_factory.createFromText(allocator, io, "foo", "ghost.ts", 40, 5);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(1, 4));

            var ghost: GhostText = .{ .editor = editor };
            defer ghost.clear();

            const proposed = try allocator.dupe(u8, "foobar");
            try std.testing.expect(try ghost.show(Range.init(1, 1, 1, 4), proposed));
            @memset(proposed, 'X');
            allocator.free(proposed);

            const injected = try editor.model.getInjectedTextInLine(1);
            defer editor.model.getAllocator().free(injected);
            try std.testing.expectEqual(@as(usize, 1), injected.len);
            try std.testing.expectEqualStrings("bar", injected[0].options.content);
        }
    };
}
