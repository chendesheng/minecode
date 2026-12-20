// Port of `vscode-textmate/src/tests/grammar.test.ts`
// (microsoft/vscode-textmate v9.3.2).
const std = @import("std");
const encoded = @import("../encodedTokenAttributes.zig");
const main = @import("../main.zig");
const theme = @import("../theme.zig");
const onigLib = @import("../onigLib.zig");
const parseRawGrammar = @import("../parseRawGrammar.zig");

fn noLoad(_: *anyopaque, _: std.Io, _: []const u8) anyerror!?*@import("../rawGrammar.zig").RawGrammar {
    return null;
}

fn expectMetadata(
    metadata: u32,
    language_id: u32,
    token_type: u8,
    contains_balanced_brackets: bool,
    font_style: i32,
    foreground: u32,
    background: u32,
) !void {
    try std.testing.expectEqual(language_id, encoded.getLanguageId(metadata));
    try std.testing.expectEqual(token_type, encoded.getTokenType(metadata));
    try std.testing.expectEqual(contains_balanced_brackets, encoded.containsBalancedBrackets(metadata));
    try std.testing.expectEqual(@as(u32, @intCast(font_style)), encoded.getFontStyle(metadata));
    try std.testing.expectEqual(foreground, encoded.getForeground(metadata));
    try std.testing.expectEqual(background, encoded.getBackground(metadata));
}

test "StackElementMetadata works" {
    const value = encoded.set(0, 1, encoded.OptionalStandardTokenType.regex, false, theme.FontStyle.underline | theme.FontStyle.bold, 101, 102);
    try expectMetadata(value, 1, encoded.StandardTokenType.regex, false, theme.FontStyle.underline | theme.FontStyle.bold, 101, 102);
}

test "StackElementMetadata can overwrite font style with strikethrough" {
    const initial = encoded.set(0, 1, encoded.OptionalStandardTokenType.regex, false, theme.FontStyle.strikethrough, 101, 102);
    try expectMetadata(initial, 1, encoded.StandardTokenType.regex, false, theme.FontStyle.strikethrough, 101, 102);
    try expectMetadata(encoded.set(initial, 0, encoded.OptionalStandardTokenType.not_set, false, theme.FontStyle.none, 0, 0), 1, encoded.StandardTokenType.regex, false, theme.FontStyle.none, 101, 102);
}

test "StackElementMetadata can work at max values" {
    const max_language_id = 255;
    const max_token_type = encoded.StandardTokenType.comment | encoded.StandardTokenType.other | encoded.StandardTokenType.regex | encoded.StandardTokenType.string;
    const max_font_style = theme.FontStyle.bold | theme.FontStyle.italic | theme.FontStyle.underline;
    const max_foreground = 511;
    const max_background = 254;
    const value = encoded.set(0, max_language_id, max_token_type, true, max_font_style, max_foreground, max_background);
    try expectMetadata(value, max_language_id, max_token_type, true, max_font_style, max_foreground, max_background);
}

test "Shadowed rules are resolved correctly" {
    // Upstream marks this test `test.skip`; keep the same status.
    return error.SkipZigTest;
}

test "StackElementMetadata can overwrite fields" {
    const initial = encoded.set(0, 1, encoded.OptionalStandardTokenType.regex, false, theme.FontStyle.underline | theme.FontStyle.bold, 101, 102);
    try expectMetadata(initial, 1, encoded.StandardTokenType.regex, false, theme.FontStyle.underline | theme.FontStyle.bold, 101, 102);

    try expectMetadata(encoded.set(initial, 2, encoded.OptionalStandardTokenType.not_set, false, theme.FontStyle.not_set, 0, 0), 2, encoded.StandardTokenType.regex, false, theme.FontStyle.underline | theme.FontStyle.bold, 101, 102);
    try expectMetadata(encoded.set(initial, 0, encoded.OptionalStandardTokenType.comment, false, theme.FontStyle.not_set, 0, 0), 1, encoded.StandardTokenType.comment, false, theme.FontStyle.underline | theme.FontStyle.bold, 101, 102);
    try expectMetadata(encoded.set(initial, 0, encoded.OptionalStandardTokenType.not_set, false, theme.FontStyle.none, 0, 0), 1, encoded.StandardTokenType.regex, false, theme.FontStyle.none, 101, 102);
    try expectMetadata(encoded.set(initial, 0, encoded.OptionalStandardTokenType.not_set, false, theme.FontStyle.not_set, 5, 0), 1, encoded.StandardTokenType.regex, false, theme.FontStyle.underline | theme.FontStyle.bold, 5, 102);
    try expectMetadata(encoded.set(initial, 0, encoded.OptionalStandardTokenType.not_set, false, theme.FontStyle.not_set, 0, 7), 1, encoded.StandardTokenType.regex, false, theme.FontStyle.underline | theme.FontStyle.bold, 101, 7);
    try expectMetadata(encoded.set(initial, 0, encoded.OptionalStandardTokenType.not_set, true, theme.FontStyle.not_set, 0, 0), 1, encoded.StandardTokenType.regex, true, theme.FontStyle.underline | theme.FontStyle.bold, 101, 102);
}

test "Fonts are correctly set" {
    const allocator = std.testing.allocator;
    var raw = try parseRawGrammar.parseRawGrammar(
        allocator,
        "{\"scopeName\":\"source.test\",\"repository\":{},\"patterns\":[{\"match\":\"\\\\bbar\\\\b\",\"name\":\"bar.test\"}]}",
        "test.json",
    );
    defer raw.deinit();

    const settings = [_]theme.RawThemeSetting{
        .{ .scope = .{ .single = "bar.test" }, .settings = .{ .font_family = "monospace", .font_size = 1.2, .line_height = 3 } },
    };
    var raw_theme = theme.RawTheme{ .settings = @constCast(&settings) };

    var onig_lib = onigLib.OnigLib.init(allocator);
    const registry = try main.Registry.init(allocator, .{
        .onig_lib = onig_lib.interface(),
        .load_grammar = noLoad,
    });
    defer registry.dispose();
    try registry.setTheme(&raw_theme, null);
    const grammar = try registry.addGrammar(&raw, null, 1, &.{});

    const result = try grammar.tokenizeLine2(std.testing.io, "bar hello", null, 0);
    try std.testing.expectEqual(@as(usize, 1), result.fonts.len);
    try std.testing.expectEqual(@as(usize, 0), result.fonts[0].start_index);
    try std.testing.expectEqual(@as(usize, 3), result.fonts[0].end_index);
    try std.testing.expectEqualStrings("monospace", result.fonts[0].font_family.?);
    try std.testing.expectEqual(@as(f64, 1.2), result.fonts[0].font_size_multiplier.?);
    try std.testing.expectEqual(@as(f64, 3), result.fonts[0].line_height_multiplier.?);
}

test "Fonts are correctly set 2" {
    const allocator = std.testing.allocator;
    var raw = try parseRawGrammar.parseRawGrammar(
        allocator,
        "{\"scopeName\":\"source.ts\",\"repository\":{},\"patterns\":[{\"match\":\"g\",\"name\":\"entity.name.function.ts\"}]}",
        "test.json",
    );
    defer raw.deinit();

    const settings = [_]theme.RawThemeSetting{
        .{ .scope = .{ .single = "entity.name.function.ts" }, .settings = .{ .font_family = "Times New Roman", .font_size = 1.3, .line_height = 3 } },
    };
    var raw_theme = theme.RawTheme{ .settings = @constCast(&settings) };

    var onig_lib = onigLib.OnigLib.init(allocator);
    const registry = try main.Registry.init(allocator, .{
        .onig_lib = onig_lib.interface(),
        .load_grammar = noLoad,
    });
    defer registry.dispose();
    try registry.setTheme(&raw_theme, null);
    const grammar = try registry.addGrammar(&raw, null, 1, &.{});

    const result = try grammar.tokenizeLine2(std.testing.io, "function g() {}", null, 0);
    try std.testing.expectEqual(@as(usize, 1), result.fonts.len);
    try std.testing.expectEqual(@as(usize, 9), result.fonts[0].start_index);
    try std.testing.expectEqual(@as(usize, 10), result.fonts[0].end_index);
    try std.testing.expectEqualStrings("Times New Roman", result.fonts[0].font_family.?);
    try std.testing.expectEqual(@as(f64, 1.3), result.fonts[0].font_size_multiplier.?);
    try std.testing.expectEqual(@as(f64, 3), result.fonts[0].line_height_multiplier.?);
}

test "emit_fonts = false disables font tracking for terminal hosts" {
    const allocator = std.testing.allocator;
    var raw = try parseRawGrammar.parseRawGrammar(
        allocator,
        "{\"scopeName\":\"source.test\",\"repository\":{},\"patterns\":[{\"match\":\"\\\\bbar\\\\b\",\"name\":\"bar.test\"}]}",
        "test.json",
    );
    defer raw.deinit();

    const settings = [_]theme.RawThemeSetting{
        .{ .scope = .{ .single = "bar.test" }, .settings = .{ .font_family = "monospace", .font_size = 1.2, .line_height = 3 } },
    };
    var raw_theme = theme.RawTheme{ .settings = @constCast(&settings) };

    var onig_lib = onigLib.OnigLib.init(allocator);
    const registry = try main.Registry.init(allocator, .{
        .onig_lib = onig_lib.interface(),
        .emit_fonts = false,
        .load_grammar = noLoad,
    });
    defer registry.dispose();
    try registry.setTheme(&raw_theme, null);
    const grammar = try registry.addGrammar(&raw, null, 1, &.{});

    const result = try grammar.tokenizeLine2(std.testing.io, "bar hello", null, 0);
    try std.testing.expectEqual(@as(usize, 0), result.fonts.len);
}

test "tokenizeLineIncremental reuses unchanged end states with zero state allocations" {
    const allocator = std.testing.allocator;
    var raw = try parseRawGrammar.parseRawGrammar(
        allocator,
        "{\"scopeName\":\"source.test\",\"repository\":{},\"patterns\":[{\"begin\":\"\\\\{\",\"end\":\"\\\\}\",\"name\":\"meta.block.test\"},{\"match\":\"[a-z]+\",\"name\":\"variable.test\"}]}",
        "test.json",
    );
    defer raw.deinit();

    var onig_lib = onigLib.OnigLib.init(allocator);
    const registry = try main.Registry.init(allocator, .{
        .onig_lib = onig_lib.interface(),
        .emit_fonts = false,
        .load_grammar = noLoad,
    });
    defer registry.dispose();
    const grammar = try registry.addGrammar(&raw, null, 1, &.{});

    var state_arena = std.heap.ArenaAllocator.init(allocator);
    defer state_arena.deinit();
    const state_alloc = state_arena.allocator();

    // Line 1 opens a block (pushes a new frame onto root).
    const first = try grammar.tokenizeLineWithStateAllocator(std.testing.io, "foo {", null, 0, state_alloc);
    const line1_end = first.rule_stack;
    // Line 2 closes and re-opens a block (`} {`) -> identical end state to line1_end.
    const second = try grammar.tokenizeLineWithStateAllocator(std.testing.io, "} {", line1_end, 0, state_alloc);
    try std.testing.expectEqual(line1_end, second.rule_stack);

    // Re-tokenize an edited version of line 1 with `prev_end_state = line1_end`
    // under a failing allocator that fails on the very first state allocation.
    var failing = std.testing.FailingAllocator.init(state_alloc, .{ .fail_index = 0 });
    const edited = try grammar.tokenizeLineIncremental(std.testing.io, "foobar {", null, line1_end, 0, failing.allocator());
    try std.testing.expectEqual(line1_end, edited.rule_stack);
    try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes);
}

test "default UTF-8 mode and tokenizeLineWithEol borrow target data with native UTF-8 byte offsets" {
    const allocator = std.testing.allocator;
    var raw = try parseRawGrammar.parseRawGrammar(
        allocator,
        "{\"scopeName\":\"source.test\",\"repository\":{},\"patterns\":[{\"match\":\"foo\",\"name\":\"keyword.test\"}]}",
        "test.json",
    );
    defer raw.deinit();

    var onig_lib = onigLib.OnigLib.init(allocator);
    const registry = try main.Registry.init(allocator, .{
        .onig_lib = onig_lib.interface(),
        .emit_fonts = false,
        .load_grammar = noLoad,
    });
    defer registry.dispose();
    const grammar = try registry.addGrammar(&raw, null, 1, &.{});

    // "a😀é " is 1 + 4 + 2 + 1 = 8 UTF-8 bytes (vs 5 UTF-16 code units).
    const line_with_eol = "a😀é foo\n";
    const result = try grammar.tokenizeLineWithEol(std.testing.io, line_with_eol, null, null, 0, grammar.arena.allocator());
    // Target slice was borrowed directly without allocating `line_buf`.
    try std.testing.expectEqual(@as(usize, 0), grammar.line_buf.capacity);
    try std.testing.expectEqual(@as(usize, 2), result.tokens.len);
    try std.testing.expectEqual(@as(usize, 0), result.tokens[0].start_index);
    try std.testing.expectEqual(@as(usize, 8), result.tokens[0].end_index);
    try std.testing.expectEqual(@as(usize, 8), result.tokens[1].start_index);
    try std.testing.expectEqual(@as(usize, 11), result.tokens[1].end_index);
    try std.testing.expectEqualStrings("foo", line_with_eol[result.tokens[1].start_index..result.tokens[1].end_index]);
}

test "Grammar.setCancelFlag aborts tokenization cleanly with error.Canceled" {
    const allocator = std.testing.allocator;
    var raw = try parseRawGrammar.parseRawGrammar(
        allocator,
        "{\"scopeName\":\"source.test\",\"repository\":{},\"patterns\":[{\"match\":\"foo\",\"name\":\"keyword.test\"}]}",
        "test.json",
    );
    defer raw.deinit();

    var onig_lib = onigLib.OnigLib.init(allocator);
    const registry = try main.Registry.init(allocator, .{
        .onig_lib = onig_lib.interface(),
        .emit_fonts = false,
        .load_grammar = noLoad,
    });
    defer registry.dispose();
    const grammar = try registry.addGrammar(&raw, null, 1, &.{});

    var cancel_flag = std.atomic.Value(bool).init(true);
    grammar.setCancelFlag(&cancel_flag);
    defer grammar.setCancelFlag(null);
    try std.testing.expectError(error.Canceled, grammar.tokenizeLine2(std.testing.io, "foo", null, 0));

    cancel_flag.store(false, .release);
    const result = try grammar.tokenizeLine2(std.testing.io, "foo", null, 0);
    try std.testing.expect(result.tokens.len > 0);
}
