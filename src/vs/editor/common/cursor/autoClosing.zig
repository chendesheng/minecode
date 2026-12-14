// Port of the auto-closing-pair typing logic from
// `src/vs/editor/common/cursor/cursorTypeEditOperations.ts`. Columns and
// language configuration strings use UTF-8 byte offsets in this port.
const std = @import("std");

const Position = @import("../core/position.zig").Position;
const Range = @import("../core/range.zig").Range;
const Selection = @import("../core/selection.zig").Selection;
const cursor_common = @import("../cursorCommon.zig");
const CursorConfiguration = cursor_common.CursorConfiguration;
const isQuote = cursor_common.isQuote;

const ConditionalPair = @import("../languages/languageConfiguration.zig").StandardAutoClosingPairConditional;
const createScopedLineTokens = @import("../languages/supports.zig").createScopedLineTokens;
const TextModel = @import("../model/textModel.zig").TextModel;

pub const AutoClosingPair = struct {
    open: []const u8,
    close: []const u8,
};

fn lineBefore(line: []const u8, column: usize) []const u8 {
    return line[0..@min(column -| 1, line.len)];
}

fn lineAfter(line: []const u8, column: usize) []const u8 {
    return line[@min(column -| 1, line.len)..];
}

fn isBeforeClosingBrace(config: *const CursorConfiguration, line_after: []const u8) bool {
    if (line_after.len == 0) return false;
    var is_before_starting = false;
    var is_before_closing = false;
    for (config.auto_closing_pairs) |pair| {
        if (std.mem.startsWith(u8, line_after, pair.open)) is_before_starting = true;
        if (std.mem.startsWith(u8, line_after, pair.close)) is_before_closing = true;
    }
    return !is_before_starting and is_before_closing;
}

fn shouldAutoCloseBefore(config: *const CursorConfiguration, ch: u8, quote: bool) bool {
    const set = if (quote) config.auto_close_before_quotes else config.auto_close_before_brackets;
    return std.mem.indexOfScalar(u8, set, ch) != null;
}

fn isWordCharacter(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

// In _findAutoClosingPairOpen the prefix of the longest candidate must
// already be in the model immediately before every cursor.
fn findAutoClosingPairOpen(
    config: *const CursorConfiguration,
    model: *TextModel,
    selections: []const Selection,
    ch: []const u8,
    already_typed: bool,
) !?*const ConditionalPair {
    var best: ?*const ConditionalPair = null;
    candidates: for (config.auto_closing_pairs) |*candidate| {
        if (best) |match| if (candidate.open.len <= match.open.len) continue;
        if (!std.mem.endsWith(u8, candidate.open, ch)) continue;
        const prefix = candidate.open[0 .. candidate.open.len - ch.len];
        if (prefix.len > 0) {
            for (selections) |selection| {
                const position = selection.getPosition();
                const column = if (already_typed) position.column - ch.len else position.column;
                if (column <= prefix.len) continue :candidates;
                const text = try model.getValueInRange(Range.init(position.lineNumber, column - prefix.len, position.lineNumber, column), null);
                defer text.deinit();
                if (!std.mem.eql(u8, text.items, prefix)) continue :candidates;
            }
        }
        best = candidate;
    }
    return best;
}

// If '(' has already inserted ')', completing '(*' only needs the '*'
// from '*)'. Prefer the longest contained opening sequence.
fn findContainedAutoClosingPair(config: *const CursorConfiguration, pair: *const ConditionalPair) ?*const ConditionalPair {
    if (pair.open.len <= 1) return null;
    var best: ?*const ConditionalPair = null;
    for (config.auto_closing_pairs) |*candidate| {
        if (candidate.open.len >= pair.open.len) continue;
        if (best) |match| if (candidate.open.len <= match.open.len) continue;
        if (std.mem.indexOf(u8, pair.open, candidate.open) != null and
            std.mem.endsWith(u8, pair.close, candidate.close)) best = candidate;
    }
    return best;
}

/// Finds the pair to auto-close for a typed character. Returns null when any
/// selection is non-empty or when language/editor conditions reject it.
pub fn findAutoClosingPair(
    config: *const CursorConfiguration,
    model: *TextModel,
    selections: []const Selection,
    ch: []const u8,
    ch_is_already_typed: bool,
) !?AutoClosingPair {
    if (selections.len == 0 or ch.len == 0) return null;
    if ((std.unicode.utf8ByteSequenceLength(ch[0]) catch return null) != ch.len) return null;
    for (selections) |selection| {
        if (!selection.isEmpty() or (ch_is_already_typed and selection.positionColumn <= ch.len)) return null;
    }

    const pair = try findAutoClosingPairOpen(config, model, selections, ch, ch_is_already_typed) orelse return null;
    const quote = isQuote(ch[0]);
    const comment = if (config.blockCommentStartToken) |start| !quote and std.mem.indexOf(u8, pair.open, start) != null else false;
    const strategy = if (quote) config.autoClosingQuotes else if (comment) config.autoClosingComments else config.autoClosingBrackets;
    if (strategy == .never) return null;

    const contained = findContainedAutoClosingPair(config, pair);
    var contained_close = if (contained) |inner| inner.close else "";

    for (selections) |selection| {
        const position = selection.getPosition();
        const before_column = if (ch_is_already_typed) position.column - ch.len else position.column;
        const line = try model.getLineContent(position.lineNumber);
        defer line.deinit();
        const before = lineBefore(line.items, before_column);
        const after = lineAfter(line.items, position.column);
        if (!std.mem.startsWith(u8, after, contained_close)) contained_close = "";

        if (after.len > 0 and strategy != .always and !isBeforeClosingBrace(config, after)) {
            const next = after[0];
            if (strategy == .beforeWhitespace) {
                if (next != ' ' and next != '\t' and next != '\n') return null;
            } else if (!shouldAutoCloseBefore(config, next, quote)) {
                return null;
            }
        }

        if (!quote and !comment and strategy != .always and !ch_is_already_typed) {
            if (model.hasUnmatchedClosingBracketAfter(Position.init(position.lineNumber, before_column), pair.open)) {
                return null;
            }
        }

        if (quote and pair.open.len == 1 and strategy != .always and before.len > 0) {
            if (isWordCharacter(before[before.len - 1])) return null;
        }

        if (!model.isCheapToTokenize(position.lineNumber)) return null;
        model.forceTokenization(position.lineNumber);
        var tokens = try model.tokenization().getLineTokens(position.lineNumber);
        defer tokens.deinit();
        const scoped = createScopedLineTokens(&tokens, before_column - 1);
        if (!pair.shouldAutoClose(scoped, before_column - scoped.firstCharOffset)) return null;
        if (pair.findNeutralCharacter()) |neutral| {
            const token_type = try model.getTokenTypeIfInsertingCharacter(position.lineNumber, before_column, neutral);
            if (!pair.isOK(token_type)) return null;
        }
    }

    return .{ .open = pair.open, .close = pair.close[0 .. pair.close.len - contained_close.len] };
}

/// Returns true when typing `ch` should overtype an existing closing
/// character instead of inserting a duplicate.
pub fn shouldOvertypeClose(
    config: *const CursorConfiguration,
    model: *TextModel,
    selections: []const Selection,
    ch: []const u8,
) !bool {
    if (config.autoClosingOvertype == .never or ch.len != 1) return false;
    for (selections) |selection| {
        if (!selection.isEmpty()) return false;
        const position = selection.getPosition();
        const line = try model.getLineContent(position.lineNumber);
        defer line.deinit();
        if (position.column > line.items.len) return false;
        if (line.items[position.column - 1] != ch[0]) return false;
    }
    for (config.auto_closing_pairs) |pair| {
        if (pair.close.len == 1 and pair.close[0] == ch[0]) return true;
    }
    return false;
}

/// Returns the range that removes an automatically inserted pair around a
/// collapsed cursor, or null.
pub fn autoClosingDeleteRange(
    config: *const CursorConfiguration,
    model: *TextModel,
    selection: Selection,
) !?Range {
    if (config.autoClosingDelete == .never or !selection.isEmpty()) return null;
    const position = selection.getPosition();
    if (position.column <= 1) return null;
    const line = try model.getLineContent(position.lineNumber);
    defer line.deinit();
    if (position.column > line.items.len) return null;

    const before = line.items[position.column - 2];
    const after = line.items[position.column - 1];
    for (config.auto_closing_pairs) |pair| {
        if (pair.open.len == 1 and pair.close.len == 1 and pair.open[0] == before and pair.close[0] == after) {
            return Range.init(position.lineNumber, position.column - 1, position.lineNumber, position.column + 1);
        }
    }
    return null;
}
