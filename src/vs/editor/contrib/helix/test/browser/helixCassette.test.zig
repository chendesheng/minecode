// Replays Helix cassettes recorded from the pinned Helix submodule.
//
// The cassettes live in `test/data/oracle`; see `scripts/oracle/README.md`.
//
// Conformance follows the reference recorder
// (`scripts/oracle/helix/record.patch`): the seed is one Helix selection per
// cursor (`Range::new(i, i + 1)`, or a point at the end of the document), and
// the recorded `cursor`/`cursors` are `Range::cursor()` values: the previous
// grapheme boundary of the head for a forward range, otherwise the head.
// Every recorded field is asserted: text, mode, selection count, raw
// anchor/head selections, the cursor set and the viewport scroll.
const std = @import("std");
const grapheme = @import("../../../../../base/common/graphemeBreak.zig");
const oracle = @import("../../../../test/common/oracleCassette.zig");
const cassettes = @import("./helixCassettes.generated.zig");
const Harness = @import("./helixTestHarness.zig").Harness;
const Editor = @import("../../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Mode = @import("../../browser/helixEngine.zig").Mode;
const Position = @import("../../../../common/core/position.zig").Position;
const Selection = @import("../../../../common/core/selection.zig").Selection;

/// Anchor/head pair in UTF-8 byte offsets of one replayed/recorded selection.
const RangeOffsets = struct { anchor: usize, head: usize };

const ActualState = struct {
    text: []u8,
    mode: Mode,
    count: usize,
    cursor: usize,
    cursors: []usize,
    /// Cursor positions as the editor view renders them. The reference's
    /// block cursor is `Range::cursor`, so the rendered caret must match the
    /// recorded cursor fields too; comparing the engine range alone does not
    /// catch a caret that sits on the selection head.
    view_cursors: []Position,
    view_cursor: Position,
    ranges: []RangeOffsets,
    scroll_top_line: usize,
    scroll_left: usize,
};

test "Helix cassette: reference corpus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    if (cassettes.files.len == 0) {
        std.debug.print("\nno embedded cassettes; regenerate with 'zig run scripts/oracle/generate_cassette_index.zig'\n", .{});
        return error.SkipZigTest;
    }

    var ran: usize = 0;
    var failures: usize = 0;
    for (cassettes.files) |file| {
        try rejectExclusionFields(file);
        const item = oracle.parseCase(arena.allocator(), file.name, file.data) catch |err| {
            std.debug.print("cassette {s}: parse failed: {s}\n", .{ file.name, @errorName(err) });
            return err;
        };
        const case = item.case;
        if (case.kind != .editor) continue;
        if (!std.mem.eql(u8, case.engine, "helix")) {
            std.debug.print("cassette {s}: expected engine \"helix\", found \"{s}\"\n", .{ item.name, case.engine });
            return error.InvalidCassette;
        }
        if (!std.mem.eql(u8, case.reference, "helix")) {
            std.debug.print("cassette {s}: expected reference \"helix\", found \"{s}\"\n", .{ item.name, case.reference });
            return error.InvalidCassette;
        }
        if (case.states.len == 0) {
            std.debug.print("CASSETTE_FAILED {s} {s}: no recorded state\n", .{ "Helix", case.case });
            failures += 1;
            continue;
        }
        ran += 1;
        runCase(arena.allocator(), case, null) catch |err| {
            std.debug.print("CASSETTE_FAILED {s} {s}: {s}\n", .{ "Helix", case.case, @errorName(err) });
            failures += 1;
            continue;
        };
    }
    if (failures > 0) {
        std.debug.print("\n{d} cassette failures ({s} lane, {d} run)\n", .{ failures, "Helix", ran });
        return error.CassetteFailures;
    }
    if (ran == 0) {
        std.debug.print("\nHelix cassette: cassettes have no recorded states.\n", .{});
        return error.SkipZigTest;
    }
}

/// The corpus must not reintroduce per-case assertion exclusions: every
/// cassette is replayed against every recorded field.
fn rejectExclusionFields(file: anytype) !void {
    const banned = [_][]const u8{ "\"assert_cursor\"", "\"assert_cursors\"", "\"cursor_gap\"" };
    for (banned) |field| {
        if (std.mem.indexOf(u8, file.data, field) != null) {
            std.debug.print(
                "cassette {s}: exclusion field {s} is not allowed\n",
                .{ file.name, field },
            );
            return error.ExcludedAssertion;
        }
    }
}

const Command = @import("../../browser/helixEngine.zig").Command;

// Substitute a recorded key or key sequence with a named command. Later input
// still goes through Helix (e.g. find targets, search prompts and inserts).
const NamedStep = struct {
    name: []const u8,
    index: usize,
    key: []const u8,
    second_key: ?[]const u8 = null,
    command: Command,
};

test "Helix cassette: named commands match recorded key sequences" {
    const examples = [_]NamedStep{
        .{ .name = "helix_lsp_workspace_diagnostics.json", .index = 0, .key = "<Space>", .second_key = "D", .command = .workspace_diagnostics_picker },
        .{ .name = "view_middle_noop.json", .index = 0, .key = "z", .second_key = "m", .command = .align_view_middle },
        .{ .name = "line_select_delete.json", .index = 0, .key = "x", .command = .extend_line },
        .{ .name = "delete_char_undo.json", .index = 1, .key = "u", .command = .earlier },
        .{ .name = "count_redo.json", .index = 9, .key = "U", .command = .later },
        .{ .name = "select_columns_flip.json", .index = 4, .key = "<A-;>", .command = .flip_selections },
        .{ .name = "select_utf8_flip.json", .index = 3, .key = "<A-;>", .command = .flip_selections },
        .{ .name = "select_cross_flip_escape.json", .index = 3, .key = "<Esc>", .command = .normal_mode },
        .{ .name = "select_matches_collapse.json", .index = 8, .key = ";", .command = .collapse_selection },
        .{ .name = "multicursor_keep_primary.json", .index = 0, .key = ",", .command = .keep_primary_selection },
        .{ .name = "insert_active_left.json", .index = 1, .key = "<Left>", .command = .move_char_left },
        .{ .name = "key_insert_down_arrow.json", .index = 1, .key = "<Down>", .command = .move_visual_line_down },
        .{ .name = "tutor_hjkl.json", .index = 3, .key = "h", .command = .move_char_left },
        .{ .name = "grapheme_zwj_move.json", .index = 0, .key = "l", .command = .move_char_right },
        .{ .name = "vertical_count.json", .index = 1, .key = "j", .command = .move_visual_line_down },
        .{ .name = "tutor_hjkl.json", .index = 2, .key = "k", .command = .move_visual_line_up },
        .{ .name = "tutor_multi_word_move.json", .index = 0, .key = "w", .command = .move_next_word_start },
        .{ .name = "delete_prev_word.json", .index = 0, .key = "b", .command = .move_prev_word_start },
        .{ .name = "delete_word_end.json", .index = 0, .key = "e", .command = .move_next_word_end },
        .{ .name = "long_word_next.json", .index = 0, .key = "W", .command = .move_next_long_word_start },
        .{ .name = "long_word_prev_punctuation.json", .index = 0, .key = "B", .command = .move_prev_long_word_start },
        .{ .name = "long_word_end.json", .index = 0, .key = "E", .command = .move_next_long_word_end },
        .{ .name = "utf8_find_next_line.json", .index = 0, .key = "f", .command = .find_next_char },
        .{ .name = "find_backward_delete.json", .index = 0, .key = "F", .command = .find_prev_char },
        .{ .name = "char_till_forward.json", .index = 0, .key = "t", .command = .find_till_char },
        .{ .name = "till_backward_delete.json", .index = 0, .key = "T", .command = .till_prev_char },
        .{ .name = "search_cycle_1.json", .index = 0, .key = "/", .command = .search },
        .{ .name = "search_backward_wrap.json", .index = 0, .key = "?", .command = .rsearch },
        .{ .name = "search_adjacent_count.json", .index = 4, .key = "n", .command = .search_next },
        .{ .name = "search_count_previous.json", .index = 6, .key = "N", .command = .search_prev },
        .{ .name = "delete_prev_word.json", .index = 1, .key = "d", .command = .delete_selection },
        .{ .name = "key_alt_d_noyank.json", .index = 2, .key = "<A-d>", .command = .delete_selection_noyank },
        .{ .name = "tutor_multi_change.json", .index = 0, .key = "c", .command = .change_selection },
        .{ .name = "key_alt_c_noyank.json", .index = 2, .key = "<A-c>", .command = .change_selection_noyank },
        .{ .name = "tutor_multi_yank_paste.json", .index = 0, .key = "y", .command = .yank },
        .{ .name = "tutor_multi_yank_paste.json", .index = 1, .key = "p", .command = .paste_after },
        .{ .name = "key_paste_before_count.json", .index = 2, .key = "P", .command = .paste_before },
        .{ .name = "key_replace_yanked_count.json", .index = 3, .key = "R", .command = .replace_with_yanked },
        .{ .name = "bulk_hx_replace_char_0.json", .index = 0, .key = "r", .command = .replace },
        .{ .name = "bulk_hx_toggle_case_0.json", .index = 0, .key = "~", .command = .switch_case },
        .{ .name = "lowercase_all.json", .index = 1, .key = "`", .command = .switch_to_lowercase },
        .{ .name = "uppercase_all.json", .index = 1, .key = "<A-`>", .command = .switch_to_uppercase },
        .{ .name = "indent_multi_on_line_break.json", .index = 1, .key = ">", .command = .indent },
        .{ .name = "unindent.json", .index = 0, .key = "<", .command = .unindent },
        .{ .name = "delete_char_undo.json", .index = 1, .key = "u", .command = .undo },
        .{ .name = "count_redo.json", .index = 9, .key = "U", .command = .redo },
        .{ .name = "key_gg_trailing.json", .index = 1, .key = "g", .second_key = "g", .command = .goto_file_start },
        .{ .name = "key_ge_trailing.json", .index = 0, .key = "g", .second_key = "e", .command = .goto_last_line },
        .{ .name = "goto_line_start.json", .index = 0, .key = "g", .second_key = "h", .command = .goto_line_start },
        .{ .name = "utf8_line_end.json", .index = 0, .key = "g", .second_key = "l", .command = .goto_line_end },
        .{ .name = "goto_first_nonblank.json", .index = 0, .key = "g", .second_key = "s", .command = .goto_first_nonwhitespace },
        .{ .name = "goto_line_count_clamped.json", .index = 1, .key = "G", .command = .goto_line },
        .{ .name = "count_goto_window_top.json", .index = 1, .key = "g", .second_key = "t", .command = .goto_window_top },
        .{ .name = "count_goto_window_bottom.json", .index = 1, .key = "g", .second_key = "b", .command = .goto_window_bottom },
        .{ .name = "key_goto_last_modification.json", .index = 3, .key = "g", .second_key = ".", .command = .goto_last_modification },
        .{ .name = "goto_line_and_page_2.json", .index = 2, .key = "g", .second_key = "k", .command = .move_line_up },
        .{ .name = "scroll_page_down_up.json", .index = 1, .key = "<C-b>", .command = .page_up },
        .{ .name = "scroll_page_down.json", .index = 0, .key = "<C-f>", .command = .page_down },
        .{ .name = "scroll_seed_mid_half_up.json", .index = 0, .key = "<C-u>", .command = .page_cursor_half_up },
        .{ .name = "scroll_seed_mid_half_down.json", .index = 0, .key = "<C-d>", .command = .page_cursor_half_down },
        .{ .name = "scroll_seed_mid_top.json", .index = 0, .key = "z", .second_key = "t", .command = .align_view_top },
        .{ .name = "align_view_bottom.json", .index = 0, .key = "z", .second_key = "b", .command = .align_view_bottom },
        .{ .name = "count_view_scroll_up.json", .index = 1, .key = "z", .second_key = "k", .command = .scroll_up },
        .{ .name = "count_view_scroll_down.json", .index = 1, .key = "z", .second_key = "j", .command = .scroll_down },
        .{ .name = "key_insert_smart_tab_after_text.json", .index = 1, .key = "<Tab>", .command = .smart_tab },
        .{ .name = "key_insert_enter.json", .index = 1, .key = "<CR>", .command = .insert_newline },
        .{ .name = "insert_active_ctrl_h.json", .index = 1, .key = "<C-h>", .command = .delete_char_backward },
        .{ .name = "insert_active_ctrl_d.json", .index = 1, .key = "<C-d>", .command = .delete_char_forward },
        .{ .name = "insert_delete_word_line_1.json", .index = 1, .key = "<C-w>", .command = .delete_word_backward },
        .{ .name = "insert_active_alt_d.json", .index = 1, .key = "<A-d>", .command = .delete_word_forward },
        .{ .name = "insert_delete_word_line_2.json", .index = 2, .key = "<C-u>", .command = .kill_to_line_start },
        .{ .name = "insert_delete_to_end.json", .index = 1, .key = "<C-k>", .command = .kill_to_line_end },
        .{ .name = "key_insert_register.json", .index = 4, .key = "<C-r>", .command = .insert_register },
        .{ .name = "match_brackets_inner.json", .index = 0, .key = "m", .second_key = "m", .command = .match_brackets },
        .{ .name = "surround_add_parens.json", .index = 3, .key = "m", .second_key = "s", .command = .surround_add },
        .{ .name = "surround_delete_closest.json", .index = 0, .key = "m", .second_key = "d", .command = .surround_delete },
        .{ .name = "count_surround_replace.json", .index = 1, .key = "m", .second_key = "r", .command = .surround_replace },
        .{ .name = "key_bracket_space_above.json", .index = 0, .key = "[", .second_key = "<Space>", .command = .add_newline_above },
        .{ .name = "key_bracket_space_below.json", .index = 0, .key = "]", .second_key = "<Space>", .command = .add_newline_below },
        .{ .name = "number_increment_count.json", .index = 2, .key = "<C-a>", .command = .increment },
        .{ .name = "number_decrement_hex.json", .index = 1, .key = "<C-x>", .command = .decrement },
        .{ .name = "search_literal_set.json", .index = 4, .key = "<A-*>", .command = .search_selection },
        .{ .name = "tutor_search_select.json", .index = 0, .key = "*", .command = .search_selection_detect_word_boundaries },
        .{ .name = "char_find_repeat_count.json", .index = 3, .key = "<A-.>", .command = .repeat_last_motion },
        .{ .name = "tutor_register.json", .index = 1, .key = "\"", .command = .select_register },
        .{ .name = "helix_shell_pipe.json", .index = 3, .key = "|", .command = .shell_pipe },
        .{ .name = "helix_shell_pipe_to.json", .index = 3, .key = "<A-|>", .command = .shell_pipe_to },
        .{ .name = "helix_shell_insert_output.json", .index = 3, .key = "!", .command = .shell_insert_output },
        .{ .name = "helix_shell_append_output.json", .index = 3, .key = "<A-!>", .command = .shell_append_output },
        .{ .name = "helix_shell_keep_pipe.json", .index = 3, .key = "$", .command = .shell_keep_pipe },
        .{ .name = "helix_lsp_select_references.json", .index = 0, .key = "<Space>", .second_key = "h", .command = .select_references_to_symbol_under_cursor },
        .{ .name = "helix_lsp_code_action.json", .index = 0, .key = "<Space>", .second_key = "a", .command = .code_action },
        .{ .name = "helix_lsp_document_symbols.json", .index = 0, .key = "<Space>", .second_key = "s", .command = .symbol_picker },
        .{ .name = "helix_lsp_workspace_symbols.json", .index = 0, .key = "<Space>", .second_key = "S", .command = .workspace_symbol_picker },
        .{ .name = "helix_lsp_hover.json", .index = 0, .key = "<Space>", .second_key = "k", .command = .hover },
        .{ .name = "helix_lsp_rename.json", .index = 0, .key = "<Space>", .second_key = "r", .command = .rename_symbol },
        .{ .name = "key_insert_end.json", .index = 1, .key = "<End>", .command = .goto_line_end_newline },
        .{ .name = "key_insert_tab.json", .index = 1, .key = "<Tab>", .command = .insert_tab },
        .{ .name = "macro_delete_replay_2.json", .index = 0, .key = "Q", .command = .record_macro },
        .{ .name = "macro_delete_replay_2.json", .index = 1, .key = "d", .command = .delete_selection },
        .{ .name = "macro_delete_replay_2.json", .index = 2, .key = "Q", .command = .record_macro },
        .{ .name = "macro_delete_replay_2.json", .index = 3, .key = "q", .command = .replay_macro },
        .{ .name = "helix_lsp_goto_definition.json", .index = 0, .key = "g", .second_key = "d", .command = .goto_definition },
        .{ .name = "helix_lsp_goto_declaration.json", .index = 0, .key = "g", .second_key = "D", .command = .goto_declaration },
        .{ .name = "helix_lsp_goto_type_definition.json", .index = 0, .key = "g", .second_key = "y", .command = .goto_type_definition },
        .{ .name = "helix_lsp_goto_reference.json", .index = 0, .key = "g", .second_key = "r", .command = .goto_reference },
        .{ .name = "helix_lsp_goto_implementation.json", .index = 0, .key = "g", .second_key = "i", .command = .goto_implementation },
        .{ .name = "helix_lsp_next_diagnostic.json", .index = 0, .key = "]", .second_key = "d", .command = .goto_next_diag },
        .{ .name = "helix_lsp_previous_diagnostic.json", .index = 0, .key = "[", .second_key = "d", .command = .goto_prev_diag },
        .{ .name = "key_insert_home.json", .index = 1, .key = "<Home>", .command = .goto_line_start },
        .{ .name = "select_break_end.json", .index = 1, .key = "g", .second_key = "l", .command = .goto_line_end },
        .{ .name = "scroll_goto_top.json", .index = 2, .key = "g", .second_key = "g", .command = .goto_file_start },
        .{ .name = "key_insert_register.json", .index = 0, .key = "\"", .command = .select_register },
        .{ .name = "insert_active_register.json", .index = 4, .key = "<C-r>", .command = .insert_register },
        .{ .name = "search_word_prefix.json", .index = 0, .key = "*", .command = .search_selection_detect_word_boundaries },
        .{ .name = "surround_add_multicursor.json", .index = 3, .key = "m", .second_key = "s", .command = .surround_add },
    };
    for (examples) |example| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        for (cassettes.files) |file| {
            if (!std.mem.eql(u8, example.name, file.name)) continue;
            const item = try oracle.parseCase(arena.allocator(), file.name, file.data);
            try std.testing.expect(example.index < item.case.keys.len);
            try std.testing.expectEqualStrings(example.key, item.case.keys[example.index]);
            if (example.second_key) |second| {
                try std.testing.expect(example.index + 1 < item.case.keys.len);
                try std.testing.expectEqualStrings(second, item.case.keys[example.index + 1]);
            }
            runCase(arena.allocator(), item.case, example) catch |err| {
                std.debug.print("helix.{s} in {s}: {s}\n", .{ @tagName(example.command), file.name, @errorName(err) });
                return err;
            };
            break;
        } else return error.MissingCassette;
    }
}

fn runCase(allocator: std.mem.Allocator, case: oracle.Case, step: ?NamedStep) !void {
    // Reproduce the reference recorder's seed protocol: the reference starts
    // from a default blank document ("\n") and replaces its contents with the
    // seed inside an undo group that the first command closes. This is part of
    // the observed history behavior (`d u` versus `x d u`).
    const seed = case.seed.buffers[case.seed.active];
    const harness = try Harness.initWithSize(allocator, "\n", case.width, case.height);
    defer harness.deinit();
    // The recording harness starts with a blank Helix scratch buffer, whose
    // default indentation style is tabs. Match that fixture configuration;
    // production commands honor the active model's indentation settings.
    harness.editor.model.updateOptions(.{
        .tabSize = 4,
        .indentSize = .{ .tabSize = 1 },
        .insertSpaces = false,
        .trimAutoWhitespace = null,
        .bracketColorizationOptions = null,
    });
    harness.editor.beginUndoGroup();
    try harness.editor.replaceRange(harness.editor.model.getFullModelRange(), seed.text);
    try seedCursors(harness, seed);
    // The reference starts from scroll position zero and then reveals the
    // seeded selection with scrolloff before the first key. Replacing the
    // seed text and selecting cursors through the editor scrolls instead, so
    // reset the viewport first, then apply the same scrolloff reveal.
    _ = harness.editor.setTopViewLine(1);
    harness.engine.revealCursor();

    for (case.keys, 0..) |token, index| {
        if (step) |named| {
            if (index == named.index + 1 and named.second_key != null) continue;
            if (index == named.index) {
                try harness.engine.executeCommand(named.command);
                continue;
            }
        }
        const event = oracle.keyEvent(token) catch |err| {
            printKeys(case);
            return err;
        };
        // Only the recorded, fixed echo fixture may start a real process.
        // Never execute arbitrary command strings from the corpus.
        if (event.key == .enter and harness.engine.shell_prompt != null) {
            try std.testing.expectEqualStrings("echo xyz", harness.engine.command_line.input.getValue());
            harness.engine.window.io = std.testing.io;
        }
        defer harness.engine.window.io = null;
        harness.sendEvent(event) catch |err| {
            printKeys(case);
            return err;
        };
    }

    const snapshot = case.states[case.states.len - 1];
    const state = snapshot.buffers[snapshot.active];
    const mode_text = state.mode orelse {
        printKeys(case);
        return error.UnsupportedCassetteMode;
    };
    try oracle.checkCommandLine(state, if (harness.mode() == .command_line) &harness.engine.command_line.input else null);
    const expected_mode = helixMode(mode_text) catch {
        printKeys(case);
        return error.UnsupportedCassetteMode;
    };

    const actual = try collectActual(allocator, harness);
    defer {
        allocator.free(actual.text);
        allocator.free(actual.cursors);
        allocator.free(actual.view_cursors);
        allocator.free(actual.ranges);
    }

    // The recorder emits ranges in document order. Check the ordinal shown
    // by the status bar before comparing the cursor sets as unordered data.
    if (state.cursors) |cursors| {
        if (cursors.len > 1) {
            const projected = try harness.editor.getSelections();
            defer harness.editor.allocator.free(projected);
            if (projected.len != cursors.len) return error.CassetteMismatch;
            const index = projected[0].documentIndex(projected);
            try std.testing.expectEqual(state.cursor orelse return error.InvalidCassette, cursors[index]);
        }
    }

    const expected_scroll = state.scroll orelse {
        std.debug.print("cassette {s}: missing recorded scroll\n", .{case.case});
        return error.MissingScroll;
    };
    const expected_cursor = offsetAtText(state.text, state.cursor orelse return error.InvalidCassette) catch
        return error.InvalidCassette;
    const expected_view_cursor = harness.editor.viewPositionOfModelPosition(Position.init(
        state.cursor.?[0],
        state.cursor.?[1],
    ));
    var mismatch = !std.mem.eql(u8, actual.text, state.text) or
        actual.mode != expected_mode or
        actual.count != (state.selection_count orelse 1) or
        actual.cursor != expected_cursor or
        !actual.view_cursor.equals(expected_view_cursor) or
        actual.scroll_top_line != expected_scroll.top_line or
        actual.scroll_left != expected_scroll.left;
    if (!mismatch) {
        if (state.cursors) |expected_cursors| {
            mismatch = !(sameCursorSet(allocator, actual.cursors, expected_cursors, state.text) catch return error.InvalidCassette) or
                !(sameViewCursorSet(allocator, harness, actual.view_cursors, expected_cursors) catch return error.InvalidCassette);
        }
    }
    if (!mismatch) {
        if (state.selections) |expected_ranges| {
            mismatch = !(sameRangeSet(allocator, actual.ranges, expected_ranges, state.text) catch return error.InvalidCassette);
            // Check what occurrence matching receives independently of the
            // engine's raw ranges and the view's block-cursor positions.
            // Insert mode uses insertion points in the editor.
            if (!mismatch and actual.mode != .insert) {
                const selections = try harness.editor.getSelectionsForTextMatch();
                defer harness.editor.allocator.free(selections);
                const ranges = try allocator.alloc(RangeOffsets, selections.len);
                defer allocator.free(ranges);
                for (selections, ranges) |selection, *range| range.* = normalizeSelection(harness, actual.text, selection);
                mismatch = !try sameRangeSet(allocator, ranges, expected_ranges, state.text);
                if (mismatch) {
                    std.debug.print("  editor text selections:", .{});
                    for (ranges) |range| printRange(harness, range);
                    std.debug.print("\n", .{});
                }
            }
        }
    }
    if (!mismatch) return;

    std.debug.print("\nHelix cassette mismatch: {s}\n", .{case.case});
    printKeys(case);
    std.debug.print("  expected: text=\"", .{});
    printEscaped(state.text);
    std.debug.print("\" mode={s} count={d} cursor={d}:{d}\n", .{
        mode_text,
        state.selection_count orelse 1,
        state.cursor.?[0],
        state.cursor.?[1],
    });
    printExpectedCursors(state);
    printExpectedSelections(state);
    std.debug.print("  expected scroll: top={d} left={d}\n", .{ expected_scroll.top_line, expected_scroll.left });
    std.debug.print("  actual:   text=\"", .{});
    printEscaped(actual.text);
    std.debug.print("\" mode={s} count={d} cursor=", .{ @tagName(actual.mode), actual.count });
    printOffset(harness, actual.cursor);
    std.debug.print("\n", .{});
    std.debug.print("  actual cursors:", .{});
    for (actual.cursors) |offset| printOffset(harness, offset);
    std.debug.print("\n", .{});
    std.debug.print("  actual view cursors:", .{});
    for (actual.view_cursors) |position| printPosition(position);
    std.debug.print("\n", .{});
    std.debug.print("  actual selections:", .{});
    for (actual.ranges) |range| printRange(harness, range);
    std.debug.print("\n", .{});
    std.debug.print("  actual scroll: top={d} left={d}\n", .{ actual.scroll_top_line, actual.scroll_left });
    return error.CassetteMismatch;
}

fn collectActual(allocator: std.mem.Allocator, harness: *Harness) !ActualState {
    const text = try harness.value();
    errdefer allocator.free(text);

    const selections = try harness.selections();
    defer harness.allocator.free(selections);

    const ranges = try allocator.alloc(RangeOffsets, selections.len);
    errdefer allocator.free(ranges);
    for (selections, 0..) |selection, index| {
        ranges[index] = normalizeSelection(harness, text, selection);
    }

    const cursors = try allocator.alloc(usize, selections.len);
    errdefer allocator.free(cursors);
    for (ranges, 0..) |range, index| cursors[index] = helixCursorOffset(text, range);
    std.mem.sort(usize, cursors, {}, std.sort.asc(usize));

    // The rendered caret is the user-visible cursor. Helix puts it on the
    // block cell (`Range::cursor`), which is the previous grapheme of a
    // forward range's head.
    const view_selections = try harness.editor.getViewSelections();
    defer harness.allocator.free(view_selections);
    const view_cursors = try allocator.alloc(Position, view_selections.len);
    errdefer allocator.free(view_cursors);
    for (view_selections, 0..) |selection, index| {
        view_cursors[index] = selection.getPosition();
    }
    sortViewCursors(view_cursors);
    const view_cursor = harness.editor.viewCursorPosition();

    const primary = normalizeSelection(harness, text, harness.primarySelection());
    const scroll = harness.scroll();
    return .{
        .text = text,
        .mode = harness.mode(),
        .count = selections.len,
        .cursor = helixCursorOffset(text, primary),
        .cursors = cursors,
        .view_cursors = view_cursors,
        .view_cursor = view_cursor,
        .ranges = ranges,
        .scroll_top_line = scroll.top_line,
        .scroll_left = scroll.left,
    };
}

/// A zero-width engine selection is the point encoding of Helix's one-grapheme
/// range (the engine always keeps the block-cursor range); widen it before
/// comparing, except at the end of the document where Helix also keeps a point.
fn normalizeSelection(harness: *Harness, text: []const u8, selection: Selection) RangeOffsets {
    const anchor = harness.editor.model.getOffsetAt(selection.getSelectionStart());
    var head = harness.editor.model.getOffsetAt(selection.getPosition());
    if (anchor == head and anchor < text.len) head = nextGraphemeOffset(text, anchor);
    return .{ .anchor = anchor, .head = head };
}

/// Helix `Range::cursor()`: block-cursor position of a range.
fn helixCursorOffset(text: []const u8, range: RangeOffsets) usize {
    return if (range.head > range.anchor) prevGraphemeOffset(text, range.head) else range.head;
}

fn seedCursors(harness: *Harness, seed: oracle.BufferSeed) !void {
    const text = seed.text;
    const cursors: []const oracle.Cursor = seed.cursors orelse &[_]oracle.Cursor{seed.cursor};
    const total_chars = std.unicode.utf8CountCodepoints(text) catch text.len;

    const selections = try std.testing.allocator.alloc(Selection, cursors.len);
    defer std.testing.allocator.free(selections);
    for (cursors, 0..) |cursor, index| {
        const offset = try offsetAtText(text, cursor);
        const char_index = std.unicode.utf8CountCodepoints(text[0..offset]) catch offset;
        const end_offset = if (char_index < total_chars)
            byteOffsetOfChar(text, char_index + 1)
        else
            offset;
        const start = harness.editor.model.getPositionAt(offset);
        const end = harness.editor.model.getPositionAt(end_offset);
        selections[index] = Selection.init(start.lineNumber, start.column, end.lineNumber, end.column);
    }
    // Seed Helix ranges through the engine so its canonical selection store
    // receives the reference one-grapheme ranges and projects the block
    // cursor to the editor.
    try harness.engine.setSelections(selections);
}

fn printKeys(case: oracle.Case) void {
    std.debug.print("  keys:", .{});
    for (case.keys) |token| std.debug.print(" {s}", .{token});
    std.debug.print("\n", .{});
}

fn printExpectedCursors(state: oracle.BufferState) void {
    const cursors = state.cursors orelse return;
    std.debug.print("  expected cursors:", .{});
    for (cursors) |cursor| std.debug.print(" {d}:{d}", .{ cursor[0], cursor[1] });
    std.debug.print("\n", .{});
}

fn printExpectedSelections(state: oracle.BufferState) void {
    const selections = state.selections orelse return;
    std.debug.print("  expected selections:", .{});
    for (selections) |selection| {
        std.debug.print(" {d}:{d}->{d}:{d}", .{
            selection.anchor[0], selection.anchor[1],
            selection.head[0],   selection.head[1],
        });
    }
    std.debug.print("\n", .{});
}

fn printOffset(harness: *Harness, offset: usize) void {
    const position = harness.editor.model.getPositionAt(offset);
    std.debug.print(" {d}:{d}", .{ position.lineNumber, position.column });
}

fn printRange(harness: *Harness, range: RangeOffsets) void {
    const anchor = harness.editor.model.getPositionAt(range.anchor);
    const head = harness.editor.model.getPositionAt(range.head);
    std.debug.print(" {d}:{d}->{d}:{d}", .{
        anchor.lineNumber, anchor.column,
        head.lineNumber,   head.column,
    });
}

fn printEscaped(text: []const u8) void {
    for (text) |byte| {
        switch (byte) {
            '\n' => std.debug.print("\\n", .{}),
            '\r' => std.debug.print("\\r", .{}),
            '\t' => std.debug.print("\\t", .{}),
            '"' => std.debug.print("\\\"", .{}),
            '\\' => std.debug.print("\\\\", .{}),
            else => if (std.ascii.isPrint(byte))
                std.debug.print("{c}", .{byte})
            else
                std.debug.print("\\x{x:0>2}", .{byte}),
        }
    }
}

fn sameCursorSet(allocator: std.mem.Allocator, actual: []const usize, expected: []const oracle.Cursor, text: []const u8) !bool {
    const expected_offsets = try allocator.alloc(usize, expected.len);
    defer allocator.free(expected_offsets);
    for (expected, 0..) |cursor, index| expected_offsets[index] = try offsetAtText(text, cursor);
    std.mem.sort(usize, expected_offsets, {}, std.sort.asc(usize));
    if (expected_offsets.len != actual.len) return false;
    for (expected_offsets, actual) |expected_offset, actual_offset| {
        if (expected_offset != actual_offset) return false;
    }
    return true;
}

fn sameViewCursorSet(
    allocator: std.mem.Allocator,
    harness: *Harness,
    actual: []const Position,
    expected: []const oracle.Cursor,
) !bool {
    if (actual.len != expected.len) return false;
    const mapped = try allocator.alloc(Position, expected.len);
    defer allocator.free(mapped);
    for (expected, 0..) |cursor, index| {
        mapped[index] = harness.editor.viewPositionOfModelPosition(Position.init(cursor[0], cursor[1]));
    }
    sortViewCursors(mapped);
    for (mapped, actual) |expected_position, actual_position| {
        if (!actual_position.equals(expected_position)) return false;
    }
    return true;
}

fn sortViewCursors(positions: []Position) void {
    const lessThan = struct {
        fn call(_: void, a: Position, b: Position) bool {
            return Position.compare(a, b) < 0;
        }
    }.call;
    std.mem.sort(Position, positions, {}, lessThan);
}

fn printPosition(position: Position) void {
    std.debug.print(" {d}:{d}", .{ position.lineNumber, position.column });
}

fn sameRangeSet(allocator: std.mem.Allocator, actual: []const RangeOffsets, expected: []const oracle.RecordedSelection, text: []const u8) !bool {
    if (expected.len != actual.len) return false;
    const expected_offsets = try allocator.alloc(RangeOffsets, expected.len);
    defer allocator.free(expected_offsets);
    const actual_sorted = try allocator.dupe(RangeOffsets, actual);
    defer allocator.free(actual_sorted);
    for (expected, 0..) |selection, index| {
        expected_offsets[index] = .{
            .anchor = try offsetAtText(text, selection.anchor),
            .head = try offsetAtText(text, selection.head),
        };
    }
    std.mem.sort(RangeOffsets, expected_offsets, {}, rangeLessThan);
    std.mem.sort(RangeOffsets, actual_sorted, {}, rangeLessThan);
    for (expected_offsets, actual_sorted) |expected_range, actual_range| {
        if (expected_range.anchor != actual_range.anchor or expected_range.head != actual_range.head) return false;
    }
    return true;
}

fn rangeLessThan(_: void, a: RangeOffsets, b: RangeOffsets) bool {
    const a_from = @min(a.anchor, a.head);
    const b_from = @min(b.anchor, b.head);
    if (a_from != b_from) return a_from < b_from;
    const a_to = @max(a.anchor, a.head);
    const b_to = @max(b.anchor, b.head);
    if (a_to != b_to) return a_to < b_to;
    return a.anchor < b.anchor;
}

/// Byte offset of a 1-based line/byte-column position in `text`.
fn offsetAtText(text: []const u8, position: oracle.Cursor) !usize {
    const line = position[0];
    const column = position[1];
    if (line == 0 or column == 0) return error.InvalidPosition;
    var current_line: usize = 1;
    var line_start: usize = 0;
    var index: usize = 0;
    while (current_line < line) {
        if (index >= text.len) return error.InvalidPosition;
        if (text[index] == '\n') current_line += 1;
        index += 1;
        line_start = index;
    }
    const offset = line_start + (column - 1);
    if (offset > text.len) return error.InvalidPosition;
    return offset;
}

fn byteOffsetOfChar(text: []const u8, char_index: usize) usize {
    var chars: usize = 0;
    var offset: usize = 0;
    while (chars < char_index and offset < text.len) : (chars += 1) {
        offset += std.unicode.utf8ByteSequenceLength(text[offset]) catch 1;
    }
    return offset;
}

fn nextGraphemeOffset(text: []const u8, offset: usize) usize {
    if (offset >= text.len) return text.len;
    var iterator = grapheme.GraphemeIterator.init(text);
    var position: usize = 0;
    while (!iterator.eol()) {
        const next = position + iterator.nextGraphemeLength();
        if (position == offset) return next;
        if (next > offset) return next;
        position = next;
    }
    return text.len;
}

/// Start of the grapheme ending at `offset` (Helix's
/// `prev_grapheme_boundary`). `offset` must be a grapheme boundary.
fn prevGraphemeOffset(text: []const u8, offset: usize) usize {
    if (offset == 0) return 0;
    var iterator = grapheme.GraphemeIterator.init(text);
    var position: usize = 0;
    var previous: usize = 0;
    while (!iterator.eol()) {
        const next = position + iterator.nextGraphemeLength();
        if (next >= offset) break;
        previous = next;
        position = next;
    }
    return previous;
}

fn helixMode(name: []const u8) !Mode {
    if (std.mem.eql(u8, name, "command_line")) return .command_line;
    if (std.mem.eql(u8, name, "normal")) return .normal;
    if (std.mem.eql(u8, name, "select")) return .select;
    if (std.mem.eql(u8, name, "insert")) return .insert;
    return error.UnsupportedCassetteMode;
}
