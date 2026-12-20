// Port of the terminal-facing part of
// `src/vs/editor/common/viewLayout/viewLineRenderer.ts`.
//
// The browser renderer produces HTML and relies on CSS for token colors and
// font styles. This port produces a flat list of runs with the token metadata
// intact, so the terminal preview can assign direct `ui.Style` values. Tabs are
// expanded here because the terminal has fixed tab stops and no CSS `tab-size`.
//
// The POC does not yet implement decorated parts, RTL isolation, whitespace or
// control-character rendering; those stay in the upstream renderer and are
// noted as follow-ups.

const std = @import("std");
const Allocator = std.mem.Allocator;

const CursorColumns = @import("../core/cursorColumns.zig").CursorColumns;
const tokens_mod = @import("../tokens/lineTokens.zig");
const IViewLineTokens = tokens_mod.IViewLineTokens;
const TokenMetadata = @import("../encodedTokenAttributes.zig").TokenMetadata;
const RenderWhitespace = @import("../config/editorOptions.zig").RenderWhitespace;
const OffsetRange = @import("../core/ranges/offsetRange.zig").OffsetRange;
const line_decorations_mod = @import("./lineDecorations.zig");
const LineDecoration = line_decorations_mod.LineDecoration;
const DecorationSegment = line_decorations_mod.DecorationSegment;
const LineDecorationsNormalizer = line_decorations_mod.LineDecorationsNormalizer;
const utf16Position = @import("../../../base/common/utf16Position.zig");

pub const RenderedPart = struct {
    text: []const u8,
    foreground: u9,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
    /// Upstream `LinePartMetadata.IS_WHITESPACE`: the run renders visible
    /// whitespace (`·`/`→` and tab padding). It carries no token metadata and
    /// paints with `editorWhitespace.foreground`.
    is_whitespace: bool = false,
    /// Normalized inline-decoration classes covering this part, if any. The
    /// slice is owned by the `RenderedLine` that produced the part.
    decoration_class: ?[]const u8 = null,
    /// Upstream `mtkcontrol`: a rendered control character that paints as
    /// white-on-dark-red, independent of the token style.
    is_control: bool = false,
    /// Upstream `mtkoverflow`: the `Show more (N)` button after a line
    /// truncated by `editor.stopRenderingLineAfter`.
    is_overflow: bool = false,
};

pub const RenderedLine = struct {
    /// Tabs-expanded UTF-8. Parts borrow slices from this buffer.
    bytes: []u8,
    parts: []RenderedPart,
    /// Normalized decoration segments; `RenderedPart.decoration_class` borrows
    /// their owned class-name strings.
    segments: []DecorationSegment = &.{},

    pub fn deinit(self: RenderedLine, allocator: Allocator) void {
        for (self.segments) |*segment| segment.deinit(allocator);
        allocator.free(self.segments);
        allocator.free(self.bytes);
        allocator.free(self.parts);
    }
};

pub const Input = struct {
    content: []const u8,
    tokens: IViewLineTokens,
    tab_size: usize = 4,
    start_visible_column: usize = 0,
    render_whitespace: RenderWhitespace = .none,
    /// Absolute byte ranges (within `content`) of the current selections.
    selection_ranges: []const OffsetRange = &.{},
    render_control_characters: bool = false,
    /// Inline decorations in model columns for this line. The renderer sorts
    /// and normalizes them; the caller keeps ownership.
    line_decorations: []const LineDecoration = &.{},
    continues_with_wrapped_line: bool = false,
    is_basic_ascii: bool = true,
    contains_rtl: bool = false,
    faux_indent_length: usize = 0,
    stop_rendering_line_after: i32 = -1,
    text_direction: ?@import("../standalone/standaloneEnums.zig").TextDirection = null,

    /// Upstream `RenderLineInput.equals`: the input is equal when every value
    /// that can change the rendered line is equal.
    pub fn equals(a: *const Input, b: *const Input) bool {
        if (!std.mem.eql(u8, a.content, b.content)) return false;
        if (!a.tokens.equals(b.tokens)) return false;
        if (!LineDecoration.equalsArr(a.line_decorations, b.line_decorations)) return false;
        if (a.tab_size != b.tab_size or
            a.start_visible_column != b.start_visible_column or
            a.render_whitespace != b.render_whitespace or
            a.render_control_characters != b.render_control_characters or
            a.continues_with_wrapped_line != b.continues_with_wrapped_line or
            a.is_basic_ascii != b.is_basic_ascii or
            a.contains_rtl != b.contains_rtl or
            a.faux_indent_length != b.faux_indent_length or
            a.stop_rendering_line_after != b.stop_rendering_line_after or
            a.text_direction != b.text_direction)
        {
            return false;
        }
        if (a.selection_ranges.len != b.selection_ranges.len) return false;
        for (a.selection_ranges, b.selection_ranges) |x, y| {
            if (x.start != y.start or x.endExclusive != y.endExclusive) return false;
        }
        return true;
    }
};

const WhitespaceContext = struct {
    mode: RenderWhitespace,
    first_non_whitespace: usize,
    last_non_whitespace: usize,
    line_length: usize,
    selection_ranges: []const OffsetRange,
    render_control_characters: bool,
    /// Synthetic wrapped-line indentation: render it as plain text and do not
    /// advance the visible column or apply whitespace/control markers.
    faux_indent_length: usize = 0,
    offset: *usize,
};

const PartRange = struct {
    start: usize,
    end: usize,
    metadata: TokenMetadata,
    decoration_class: ?[]const u8 = null,
    is_whitespace: bool = false,
    is_control: bool = false,
    is_overflow: bool = false,
};

const PartKind = enum { normal, whitespace, control, overflow };

/// Collects the rendered pieces of one content span as `PartRange`s. The
/// expansion splits at visible-whitespace/control boundaries so every special
/// run becomes an upstream `mtkw`/`mtkcontrol` style part.
const PartSink = struct {
    ranges: *std.ArrayList(PartRange),
    metadata: TokenMetadata,
    decoration_class: ?[]const u8,

    fn emit(self: *const PartSink, allocator: Allocator, start: usize, end: usize, kind: PartKind) !void {
        if (end <= start) return;
        try self.ranges.append(allocator, .{
            .start = start,
            .end = end,
            // Upstream special parts do not inherit the token style.
            .metadata = if (kind == .normal) self.metadata else TokenMetadata.default,
            .decoration_class = self.decoration_class,
            .is_whitespace = kind == .whitespace,
            .is_control = kind == .control,
            .is_overflow = kind == .overflow,
        });
    }
};

/// Cell offset of a view column in the line's rendered content.
///
/// Terminal replacement for upstream `CharacterMapping.getHorizontalOffset`.
/// The browser stores the pixel offset next to every character while it builds
/// the spans; the terminal computes the same offset from the columns and tab
/// stops it uses for rendering. The offset is relative to the line content
/// (including a wrapped continuation line's synthetic indentation), not to the
/// editor viewport.
pub fn horizontalOffsetForColumn(
    content: []const u8,
    column: usize,
    tab_size: usize,
    start_visible_column: usize,
) usize {
    const target = @min(column -| 1, content.len);
    var offset: usize = 0;
    var visible_column = start_visible_column;
    var cell_offset: usize = 0;
    while (offset < target) {
        const len = std.unicode.utf8ByteSequenceLength(content[offset]) catch 1;
        const safe_len = @min(len, content.len - offset);
        const cp = std.unicode.utf8Decode(content[offset .. offset + safe_len]) catch @as(u21, content[offset]);
        const next = CursorColumns.nextVisibleColumn(cp, visible_column, tab_size);
        cell_offset += next - visible_column;
        visible_column = next;
        offset += safe_len;
    }
    return cell_offset;
}

/// Expands tabs in `content` for a terminal with `tab_size` columns.
pub fn expandTabs(
    allocator: Allocator,
    content: []const u8,
    tab_size: usize,
    start_column: usize,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var column = start_column;
    var offset: usize = 0;
    var whitespace = WhitespaceContext{
        .mode = .none,
        .first_non_whitespace = 0,
        .last_non_whitespace = 0,
        .line_length = content.len,
        .selection_ranges = &.{},
        .render_control_characters = false,
        .offset = &offset,
    };
    try appendExpanded(&out, allocator, content, tab_size, &column, &whitespace, null);
    return out.toOwnedSlice(allocator);
}

fn appendExpanded(
    out: *std.ArrayList(u8),
    allocator: Allocator,
    text: []const u8,
    tab_size: usize,
    column: *usize,
    whitespace: *WhitespaceContext,
    parts: ?*PartSink,
) !void {
    var offset: usize = 0;
    var chunk_open = false;
    var chunk_start: usize = 0;
    var chunk_kind: PartKind = .normal;
    while (offset < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[offset]) catch 1;
        const safe_len = @min(len, text.len - offset);
        const cp = std.unicode.utf8Decode(text[offset .. offset + safe_len]) catch @as(u21, text[offset]);
        const absolute = whitespace.offset.*;
        const in_faux_indent = absolute < whitespace.faux_indent_length;
        const render_whitespace = !in_faux_indent and shouldRenderWhitespace(whitespace, absolute);
        const control = !in_faux_indent and whitespace.render_control_characters and isControlCharacter(cp);
        const is_whitespace = !in_faux_indent and render_whitespace and (cp == '\t' or cp == ' ');
        const kind: PartKind = if (control) .control else if (is_whitespace) .whitespace else .normal;
        const output_start = out.items.len;

        // Close the current upstream-style part when the visible kind changes.
        if (parts) |sink| {
            if (chunk_open and kind != chunk_kind) {
                try sink.emit(allocator, chunk_start, output_start, chunk_kind);
                chunk_open = false;
            }
            if (!chunk_open) {
                chunk_start = output_start;
                chunk_kind = kind;
                chunk_open = true;
            }
        }

        if (in_faux_indent) {
            // The synthetic wrapped-line indent is emitted as plain text with
            // no token class; upstream does not advance `visibleColumn`
            // through it (so tab stops start at `startVisibleColumn`).
            try out.appendSlice(allocator, text[offset .. offset + safe_len]);
        } else if (cp == '\t') {
            const next = CursorColumns.nextRenderTabStop(column.*, tab_size);
            var spaces = next - column.*;
            if (render_whitespace) {
                try out.appendSlice(allocator, "\xE2\x86\x92");
                spaces -= 1;
            }
            while (spaces > 0) : (spaces -= 1) try out.append(allocator, ' ');
            column.* = next;
        } else if (cp == ' ' and render_whitespace) {
            try out.appendSlice(allocator, "\xC2\xB7");
            column.* += 1;
        } else if (control) {
            try appendControlCharacter(out, allocator, cp);
            column.* += controlWidth(cp);
        } else {
            switch (cp) {
                0xFEFF, 0x2028, 0x2029, 0x0085 => {
                    try out.appendSlice(allocator, "\xEF\xBF\xBD");
                    column.* += 1;
                },
                else => {
                    try out.appendSlice(allocator, text[offset .. offset + safe_len]);
                    column.* = CursorColumns.nextVisibleColumn(cp, column.*, tab_size);
                },
            }
        }
        whitespace.offset.* += safe_len;
        offset += safe_len;
    }
    if (parts) |sink| {
        if (chunk_open) try sink.emit(allocator, chunk_start, out.items.len, chunk_kind);
    }
}

/// Upstream `isControlCharacter`: C0 except tab, DEL and the Unicode
/// directional formatting characters.
fn isControlCharacter(cp: u21) bool {
    if (cp < 32) return cp != '\t';
    if (cp == 127) return true;
    return (cp >= 0x202A and cp <= 0x202E) or
        (cp >= 0x2066 and cp <= 0x2069) or
        (cp >= 0x200E and cp <= 0x200F) or
        cp == 0x061C;
}

fn controlWidth(cp: u21) usize {
    return if (cp < 32 or cp == 127) 1 else 8;
}

fn appendControlCharacter(out: *std.ArrayList(u8), allocator: Allocator, cp: u21) !void {
    var buffer: [16]u8 = undefined;
    if (cp < 32) {
        const encoded_len = std.unicode.utf8Encode(0x2400 + cp, &buffer) catch unreachable;
        try out.appendSlice(allocator, buffer[0..encoded_len]);
    } else if (cp == 127) {
        const encoded_len = std.unicode.utf8Encode(0x2421, &buffer) catch unreachable;
        try out.appendSlice(allocator, buffer[0..encoded_len]);
    } else {
        // Upstream renders `[U+XXXX]` and advances eight cells.
        const text = std.fmt.bufPrint(&buffer, "[U+{X:0>4}]", .{cp}) catch unreachable;
        try out.appendSlice(allocator, text);
    }
}

fn shouldRenderWhitespace(context: *const WhitespaceContext, absolute_index: usize) bool {
    return switch (context.mode) {
        .all => true,
        .boundary => absolute_index < context.first_non_whitespace or absolute_index > context.last_non_whitespace,
        .trailing => absolute_index > context.last_non_whitespace,
        // Selection mode receives the view selections as absolute byte ranges
        // into `content` (the terminal model's column unit) and renders only
        // the whitespace inside them, like upstream `_applyRenderWhitespace`.
        .selection => blk: {
            for (context.selection_ranges) |range| {
                if (absolute_index >= range.start and absolute_index < range.endExclusive) break :blk true;
            }
            break :blk false;
        },
        .none => false,
    };
}

fn firstNonWhitespace(content: []const u8) usize {
    return firstNonWhitespaceFrom(content, 0);
}

fn firstNonWhitespaceFrom(content: []const u8, start: usize) usize {
    for (content[start..], start..) |byte, index| {
        if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n') return index;
    }
    return content.len;
}

fn lastNonWhitespace(content: []const u8) usize {
    var index = content.len;
    while (index > 0) {
        index -= 1;
        const byte = content[index];
        if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n') return index;
    }
    return content.len;
}

pub fn renderLine(allocator: Allocator, input: Input) !RenderedLine {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var ranges: std.ArrayList(PartRange) = .empty;
    errdefer ranges.deinit(allocator);

    // Upstream `_applyInlineDecorations` sorts and normalizes the line
    // decorations before merging them into the token parts.
    var segments: []DecorationSegment = &.{};
    errdefer {
        for (segments) |*segment| segment.deinit(allocator);
        allocator.free(segments);
    }
    if (input.line_decorations.len > 0) {
        const sorted = try allocator.dupe(LineDecoration, input.line_decorations);
        defer allocator.free(sorted);
        std.mem.sort(LineDecoration, sorted, {}, LineDecoration.lessThan);
        var normalized = try LineDecorationsNormalizer.normalize(allocator, input.content, sorted);
        segments = try normalized.toOwnedSlice(allocator);
    }

    // Upstream `resolveRenderLineInput`: truncate at
    // `stopRenderingLineAfter` in UTF-16 units and append the overflow button.
    const total_units = utf16Position.utf16OffsetForColumn(input.content, input.content.len + 1) - 1;
    var content_end = input.content.len;
    var overflowing_char_count: usize = 0;
    if (input.stop_rendering_line_after >= 0) {
        const stop_units: usize = @intCast(input.stop_rendering_line_after);
        if (stop_units < total_units) {
            content_end = utf16Position.columnForUtf16Offset(input.content, stop_units + 1) - 1;
            overflowing_char_count = total_units - stop_units;
        }
    }

    // The synthetic wrapped-line indent is a plain, unmarked prefix. Upstream
    // emits it as an empty-class part and starts the visible column at
    // `startVisibleColumn` after it.
    const indent_end = @min(input.faux_indent_length, content_end);
    var column = input.start_visible_column;
    var whitespace_offset: usize = indent_end;
    var whitespace = WhitespaceContext{
        .mode = input.render_whitespace,
        .first_non_whitespace = firstNonWhitespaceFrom(input.content, indent_end),
        .last_non_whitespace = lastNonWhitespace(input.content),
        .line_length = input.content.len,
        .selection_ranges = input.selection_ranges,
        .render_control_characters = input.render_control_characters,
        .faux_indent_length = indent_end,
        .offset = &whitespace_offset,
    };
    if (indent_end > 0) {
        const start = bytes.items.len;
        try bytes.appendSlice(allocator, input.content[0..indent_end]);
        try ranges.append(allocator, .{
            .start = start,
            .end = bytes.items.len,
            .metadata = TokenMetadata.default,
        });
    }
    const token_count = input.tokens.getCount();

    if (token_count == 0) {
        if (indent_end < content_end) {
            try appendSpan(
                &bytes,
                &ranges,
                allocator,
                input.content,
                indent_end,
                content_end,
                TokenMetadata.default,
                segments,
                input.tab_size,
                &column,
                &whitespace,
            );
        }
    } else {
        var offset: usize = indent_end;
        var index: usize = 0;
        while (index < token_count) : (index += 1) {
            const end = @min(@min(input.tokens.getEndOffset(index), input.content.len), content_end);
            if (end <= offset) continue;
            try appendSpan(
                &bytes,
                &ranges,
                allocator,
                input.content,
                offset,
                end,
                input.tokens.getMetadata(index),
                segments,
                input.tab_size,
                &column,
                &whitespace,
            );
            offset = end;
        }
        if (offset < content_end) {
            try appendSpan(
                &bytes,
                &ranges,
                allocator,
                input.content,
                offset,
                content_end,
                TokenMetadata.default,
                segments,
                input.tab_size,
                &column,
                &whitespace,
            );
        }
    }

    if (overflowing_char_count > 0) {
        const overflow_text = try std.fmt.allocPrint(allocator, "Show more ({d})", .{overflowing_char_count});
        defer allocator.free(overflow_text);
        const start = bytes.items.len;
        try bytes.appendSlice(allocator, overflow_text);
        try ranges.append(allocator, .{
            .start = start,
            .end = bytes.items.len,
            .metadata = TokenMetadata.default,
            .is_overflow = true,
        });
    }

    const parts = try allocator.alloc(RenderedPart, ranges.items.len);
    errdefer allocator.free(parts);
    const owned_bytes = try bytes.toOwnedSlice(allocator);
    errdefer allocator.free(owned_bytes);

    for (ranges.items, 0..) |range, i| {
        const metadata = range.metadata;
        parts[i] = .{
            .text = owned_bytes[range.start..range.end],
            .foreground = metadata.foreground,
            .bold = metadata.fontStyle.bold,
            .italic = metadata.fontStyle.italic,
            .underline = metadata.fontStyle.underline,
            .strikethrough = metadata.fontStyle.strikethrough,
            .is_whitespace = range.is_whitespace,
            .is_control = range.is_control,
            .is_overflow = range.is_overflow,
            .decoration_class = range.decoration_class,
        };
    }
    ranges.deinit(allocator);

    return .{ .bytes = owned_bytes, .parts = parts, .segments = segments };
}

/// Appends one content span, split at normalized decoration boundaries, as
/// rendered parts. This is the run-based counterpart of upstream
/// `_applyInlineDecorations`: each output part carries the merged class names
/// of the decorations active over its content range.
fn appendSpan(
    bytes: *std.ArrayList(u8),
    ranges: *std.ArrayList(PartRange),
    allocator: Allocator,
    content: []const u8,
    span_start: usize,
    span_end: usize,
    metadata: TokenMetadata,
    segments: []const DecorationSegment,
    tab_size: usize,
    column: *usize,
    whitespace: *WhitespaceContext,
) !void {
    var position = span_start;
    var segment_index: usize = 0;
    while (position < span_end) {
        while (segment_index < segments.len and segments[segment_index].endOffset + 1 <= position) {
            segment_index += 1;
        }

        var piece_end = span_end;
        var decoration_class: ?[]const u8 = null;
        if (segment_index < segments.len) {
            const segment = segments[segment_index];
            if (segment.startOffset <= position) {
                piece_end = @min(span_end, segment.endOffset + 1);
                decoration_class = segment.className;
                if (piece_end == segment.endOffset + 1 and piece_end < span_end) {
                    segment_index += 1;
                }
            } else if (segment.startOffset < piece_end) {
                piece_end = segment.startOffset;
            }
        }

        var sink = PartSink{
            .ranges = ranges,
            .metadata = metadata,
            .decoration_class = decoration_class,
        };
        try appendExpanded(bytes, allocator, content[position..piece_end], tab_size, column, whitespace, &sink);
        position = piece_end;
    }
}

test "expandTabs: tab stops are relative to the visible column" {
    const allocator = std.testing.allocator;
    const text = try expandTabs(allocator, "a\tb", 4, 0);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("a   b", text);

    const shifted = try expandTabs(allocator, "\tx", 4, 2);
    defer allocator.free(shifted);
    try std.testing.expectEqualStrings("  x", shifted);
}

test "expandTabs: CJK advances two columns" {
    const allocator = std.testing.allocator;
    const text = try expandTabs(allocator, "中\tx", 4, 0);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("中  x", text);
}

fn renderTestLine(allocator: Allocator, content: []const u8, mode: RenderWhitespace) ![]u8 {
    const languages = @import("../languages.zig");
    const line_tokens = @import("../tokens/lineTokens.zig");
    var codec = try languages.LanguageIdCodec.init(allocator);
    defer codec.deinit();
    var owned: std.ArrayList(u8) = .empty;
    errdefer owned.deinit(allocator);
    try owned.appendSlice(allocator, content);
    var tokens = try line_tokens.LineTokens.createEmpty(allocator, owned, &codec);
    defer tokens.deinit();
    const rendered = try renderLine(allocator, .{
        .content = content,
        .tokens = line_tokens.IViewLineTokens.init(&tokens),
        .tab_size = 4,
        .render_whitespace = mode,
    });
    defer rendered.deinit(allocator);
    return allocator.dupe(u8, rendered.bytes);
}

test "renderLine: visible whitespace modes" {
    const allocator = std.testing.allocator;

    const all = try renderTestLine(allocator, "  a b  ", .all);
    defer allocator.free(all);
    try std.testing.expectEqualStrings("\u{00B7}\u{00B7}a\u{00B7}b\u{00B7}\u{00B7}", all);

    const boundary = try renderTestLine(allocator, "  a b  ", .boundary);
    defer allocator.free(boundary);
    try std.testing.expectEqualStrings("\u{00B7}\u{00B7}a b\u{00B7}\u{00B7}", boundary);

    const trailing = try renderTestLine(allocator, "  a b  ", .trailing);
    defer allocator.free(trailing);
    try std.testing.expectEqualStrings("  a b\u{00B7}\u{00B7}", trailing);

    const tabs = try renderTestLine(allocator, "a\tb", .all);
    defer allocator.free(tabs);
    try std.testing.expectEqualStrings("a\u{2192}  b", tabs);

    const none = try renderTestLine(allocator, "a\tb", .none);
    defer allocator.free(none);
    try std.testing.expectEqualStrings("a   b", none);
}

test "renderLine: visible whitespace becomes whitespace parts without token styles" {
    const allocator = std.testing.allocator;
    const languages = @import("../languages.zig");
    const line_tokens = @import("../tokens/lineTokens.zig");
    var codec = try languages.LanguageIdCodec.init(allocator);
    defer codec.deinit();
    var owned: std.ArrayList(u8) = .empty;
    errdefer owned.deinit(allocator);
    try owned.appendSlice(allocator, "  a b  ");
    var tokens = try line_tokens.LineTokens.createEmpty(allocator, owned, &codec);
    defer tokens.deinit();

    const rendered = try renderLine(allocator, .{
        .content = "  a b  ",
        .tokens = line_tokens.IViewLineTokens.init(&tokens),
        .tab_size = 4,
        .render_whitespace = .all,
    });
    defer rendered.deinit(allocator);

    try std.testing.expectEqualStrings("\u{00B7}\u{00B7}a\u{00B7}b\u{00B7}\u{00B7}", rendered.bytes);
    try std.testing.expectEqual(@as(usize, 5), rendered.parts.len);
    try std.testing.expectEqualStrings("\u{00B7}\u{00B7}", rendered.parts[0].text);
    try std.testing.expect(rendered.parts[0].is_whitespace);
    try std.testing.expectEqual(TokenMetadata.default.foreground, rendered.parts[0].foreground);
    try std.testing.expectEqualStrings("a", rendered.parts[1].text);
    try std.testing.expect(!rendered.parts[1].is_whitespace);
    try std.testing.expectEqualStrings("\u{00B7}", rendered.parts[2].text);
    try std.testing.expect(rendered.parts[2].is_whitespace);
    try std.testing.expectEqualStrings("b", rendered.parts[3].text);
    try std.testing.expect(!rendered.parts[3].is_whitespace);
    try std.testing.expectEqualStrings("\u{00B7}\u{00B7}", rendered.parts[4].text);
    try std.testing.expect(rendered.parts[4].is_whitespace);
}

test "renderLine: rendered tabs are a single whitespace part including padding" {
    const allocator = std.testing.allocator;
    const languages = @import("../languages.zig");
    const line_tokens = @import("../tokens/lineTokens.zig");
    var codec = try languages.LanguageIdCodec.init(allocator);
    defer codec.deinit();
    var owned: std.ArrayList(u8) = .empty;
    errdefer owned.deinit(allocator);
    try owned.appendSlice(allocator, "a\tb");
    var tokens = try line_tokens.LineTokens.createEmpty(allocator, owned, &codec);
    defer tokens.deinit();

    const rendered = try renderLine(allocator, .{
        .content = "a\tb",
        .tokens = line_tokens.IViewLineTokens.init(&tokens),
        .tab_size = 4,
        .render_whitespace = .all,
    });
    defer rendered.deinit(allocator);

    try std.testing.expectEqualStrings("a\u{2192}  b", rendered.bytes);
    try std.testing.expectEqual(@as(usize, 3), rendered.parts.len);
    try std.testing.expectEqualStrings("\u{2192}  ", rendered.parts[1].text);
    try std.testing.expect(rendered.parts[1].is_whitespace);
    try std.testing.expectEqualStrings("b", rendered.parts[2].text);
}

test "renderLine: selection-only whitespace" {
    const allocator = std.testing.allocator;
    const languages = @import("../languages.zig");
    const line_tokens = @import("../tokens/lineTokens.zig");
    var codec = try languages.LanguageIdCodec.init(allocator);
    defer codec.deinit();
    var owned: std.ArrayList(u8) = .empty;
    errdefer owned.deinit(allocator);
    try owned.appendSlice(allocator, "  a  ");
    var tokens = try line_tokens.LineTokens.createEmpty(allocator, owned, &codec);
    defer tokens.deinit();

    const ranges = [_]OffsetRange{OffsetRange.init(0, 1)};
    const rendered = try renderLine(allocator, .{
        .content = "  a  ",
        .tokens = line_tokens.IViewLineTokens.init(&tokens),
        .tab_size = 4,
        .render_whitespace = .selection,
        .selection_ranges = &ranges,
    });
    defer rendered.deinit(allocator);
    try std.testing.expectEqualStrings("\u{00B7} a  ", rendered.bytes);
}

test "renderLine: control characters become Unicode control pictures" {
    const allocator = std.testing.allocator;
    const languages = @import("../languages.zig");
    const line_tokens = @import("../tokens/lineTokens.zig");
    var codec = try languages.LanguageIdCodec.init(allocator);
    defer codec.deinit();
    var owned: std.ArrayList(u8) = .empty;
    errdefer owned.deinit(allocator);
    try owned.appendSlice(allocator, "a\x01b");
    var tokens = try line_tokens.LineTokens.createEmpty(allocator, owned, &codec);
    defer tokens.deinit();

    const rendered = try renderLine(allocator, .{
        .content = "a\x01b",
        .tokens = line_tokens.IViewLineTokens.init(&tokens),
        .render_control_characters = true,
    });
    defer rendered.deinit(allocator);
    try std.testing.expectEqualStrings("a\u{2401}b", rendered.bytes);
}

test "renderLine: inline decorations split parts and merge classes" {
    const allocator = std.testing.allocator;
    const languages = @import("../languages.zig");
    const line_tokens = @import("../tokens/lineTokens.zig");
    const inline_mod = @import("../viewModel/inlineDecorations.zig");
    const Range = @import("../core/range.zig").Range;

    var codec = try languages.LanguageIdCodec.init(allocator);
    defer codec.deinit();
    var owned: std.ArrayList(u8) = .empty;
    errdefer owned.deinit(allocator);
    try owned.appendSlice(allocator, "abcabc");
    var tokens = try line_tokens.LineTokens.createEmpty(allocator, owned, &codec);
    defer tokens.deinit();

    const inline_decorations = [_]inline_mod.InlineDecoration{
        inline_mod.InlineDecoration.init(Range.init(1, 1, 1, 4), "c1", .Regular),
        inline_mod.InlineDecoration.init(Range.init(1, 3, 1, 4), "c2", .Regular),
    };
    const line_decorations = try LineDecoration.filter(allocator, &inline_decorations, 1, 1, 500);
    defer allocator.free(line_decorations);

    const rendered = try renderLine(allocator, .{
        .content = "abcabc",
        .tokens = line_tokens.IViewLineTokens.init(&tokens),
        .tab_size = 4,
        .line_decorations = line_decorations,
    });
    defer rendered.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 3), rendered.parts.len);
    try std.testing.expectEqualStrings("ab", rendered.parts[0].text);
    try std.testing.expectEqualStrings("c1", rendered.parts[0].decoration_class.?);
    try std.testing.expectEqualStrings("c", rendered.parts[1].text);
    try std.testing.expectEqualStrings("c1 c2", rendered.parts[1].decoration_class.?);
    try std.testing.expectEqualStrings("abc", rendered.parts[2].text);
    try std.testing.expect(rendered.parts[2].decoration_class == null);
}

const TestRenderOptions = struct {
    render_whitespace: RenderWhitespace = .none,
    render_control_characters: bool = false,
    stop_rendering_line_after: i32 = -1,
    faux_indent_length: usize = 0,
};

fn renderTestInput(allocator: Allocator, content: []const u8, options: TestRenderOptions) !RenderedLine {
    const languages = @import("../languages.zig");
    const line_tokens = @import("../tokens/lineTokens.zig");
    var codec = try languages.LanguageIdCodec.init(allocator);
    defer codec.deinit();
    var owned: std.ArrayList(u8) = .empty;
    errdefer owned.deinit(allocator);
    try owned.appendSlice(allocator, content);
    var tokens = try line_tokens.LineTokens.createEmpty(allocator, owned, &codec);
    defer tokens.deinit();
    return renderLine(allocator, .{
        .content = content,
        .tokens = line_tokens.IViewLineTokens.init(&tokens),
        .tab_size = 4,
        .render_whitespace = options.render_whitespace,
        .render_control_characters = options.render_control_characters,
        .stop_rendering_line_after = options.stop_rendering_line_after,
        .faux_indent_length = options.faux_indent_length,
    });
}

test "renderLine: faux indent is unmarked plain text and does not advance tab stops" {
    const allocator = std.testing.allocator;
    const plain = try renderTestInput(allocator, "  x", .{
        .render_whitespace = .all,
        .faux_indent_length = 2,
    });
    defer plain.deinit(allocator);
    try std.testing.expectEqualStrings("  x", plain.bytes);
    try std.testing.expectEqual(@as(usize, 2), plain.parts.len);
    try std.testing.expect(!plain.parts[0].is_whitespace);
    try std.testing.expectEqualStrings("  ", plain.parts[0].text);

    // The visible column starts at the configured start column, not after the
    // synthetic indent: a tab at the first real character still reaches stop 4.
    const tabbed = try renderTestInput(allocator, "  \tx", .{
        .render_whitespace = .all,
        .faux_indent_length = 2,
    });
    defer tabbed.deinit(allocator);
    try std.testing.expectEqualStrings("  \u{2192}   x", tabbed.bytes);
}

test "renderLine: control characters use control pictures, DEL and [U+XXXX]" {
    const allocator = std.testing.allocator;
    const rendered = try renderTestInput(allocator, "\x01\x7f\u{202A}", .{
        .render_control_characters = true,
    });
    defer rendered.deinit(allocator);
    try std.testing.expectEqualStrings("\u{2401}\u{2421}[U+202A]", rendered.bytes);
    // Adjacent controls form one contiguous control run; it carries the
    // upstream `mtkcontrol` style for the whole run.
    try std.testing.expectEqual(@as(usize, 1), rendered.parts.len);
    try std.testing.expect(rendered.parts[0].is_control);
    try std.testing.expectEqualStrings("\u{2401}\u{2421}[U+202A]", rendered.parts[0].text);
}

test "renderLine: control characters stay raw when disabled, payload replacements match upstream" {
    const allocator = std.testing.allocator;
    const rendered = try renderTestInput(allocator, "\x01\u{FEFF}\u{2028}", .{});
    defer rendered.deinit(allocator);
    try std.testing.expectEqualStrings("\x01\u{FFFD}\u{FFFD}", rendered.bytes);
    try std.testing.expect(!rendered.parts[0].is_control);
}

test "renderLine: stopRenderingLineAfter truncates and appends the overflow button" {
    const allocator = std.testing.allocator;
    const rendered = try renderTestInput(allocator, "abcdef", .{
        .stop_rendering_line_after = 3,
    });
    defer rendered.deinit(allocator);
    try std.testing.expectEqualStrings("abcShow more (3)", rendered.bytes);
    try std.testing.expect(rendered.parts.len >= 2);
    try std.testing.expect(rendered.parts[rendered.parts.len - 1].is_overflow);
    try std.testing.expectEqualStrings("Show more (3)", rendered.parts[rendered.parts.len - 1].text);
}
