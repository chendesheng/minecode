// Native Helix editing engine.
//
// Deliberate Zig addition, not a VS Code upstream port. The engine owns only
// Helix command state: pending prefixes, count, registers, search, macros and
// the last inserted text. Selections, cursor state, viewport and undo/redo stay
// in the editor (`ITextEditor`). Helix is selection-first: movements build a
// selection, and `d`/`c`/`y` act on that selection.
// Named commands reuse the default key actions. Insert-mode edits delegate
// to the editor's keyboard input and track its changes. Structural commands
// and Smart Tab use language providers exclusively (see helixStructure.zig).
// Language features, pickers and split navigation use registered editor and
// workbench actions. The host has a single clipboard for both + and *.
// Subword motions use Oniguruma’s Unicode case tables. The editor supplies
// linear history and visible Quick Diff changes. Comparison panes use VS Code's
// wrapping change commands and widget endpoints instead of buffer selections.
// Pane actions operate on groups.
// Recorded macros retain named commands alongside physical keys so a custom
// binding can be replayed without synthesizing the Helix default key.
// Helix's ui::raw_regex_prompt uses the status InputBox for edits and the
// model matcher for regexes. The host exposes vertical view lines for abort
// and a status message in place of Helix's invalid-regex popup.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Position = @import("../../../common/core/position.zig").Position;
const String = @import("../../../../base/common/strings.zig").String;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const eol_counter = @import("../../../common/core/misc/eolCounter.zig");
const text_model_search = @import("../../../common/model/textModelSearch.zig");
const SearchData = @import("../../../common/model.zig").SearchData;
const FindMatch = @import("../../../common/model.zig").FindMatch;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const structure = @import("./helixStructure.zig");
const helixSelection = @import("./helixSelection.zig");
const TextReader = @import("../../modal/common/textReader.zig").TextReader;
const bracket_text_objects = @import("../../../common/model/bracketPairsTextModelPart/bracketTextObjects.zig");
const InternalModelContentChangeEvent = @import("../../../common/textModelEvents.zig").InternalModelContentChangeEvent;
const keymap = @import("../../modal/common/keymap.zig");
const CommandLine = @import("../../modal/common/commandLine.zig").CommandLine;
const modal_host = @import("../../modal/common/modalHost.zig");
const clipboard = @import("../../../../platform/clipboard/common/clipboardService.zig");
const ui = @import("ui");
const onig = @import("oniguruma");

const ITextEditor = modal_host.ITextEditor;
const IWindowService = modal_host.IWindowService;
const ICommandService = modal_host.ICommandService;
const KeyInputEvent = modal_host.KeyInputEvent;

/// Helix's default `scrolloff`. The reference keeps the cursor at least this
/// many view lines away from the viewport edges, clipped for short viewports.
const HELIX_SCROLLOFF: usize = 5;

/// Implemented static keymap commands from Helix 25.07.1.
/// The extension publishes these names under the helix. namespace.
pub const Command = enum {
    normal_mode,
    select_mode,
    exit_select_mode,
    command_mode,
    insert_mode,
    append_mode,
    insert_at_line_start,
    insert_at_line_end,
    open_below,
    open_above,
    select_regex,
    split_selection,
    align_selections,
    trim_selections,
    collapse_selection,
    keep_primary_selection,
    copy_selection_on_next_line,
    rotate_selections_backward,
    rotate_selections_forward,
    select_all,
    extend_line_below,
    extend_to_line_bounds,
    join_selections,
    keep_selections,
    format_selections,
    split_selection_on_newline,
    merge_selections,
    merge_consecutive_selections,
    flip_selections,
    ensure_selections_forward,
    remove_primary_selection,
    copy_selection_on_prev_line,
    rotate_selection_contents_backward,
    rotate_selection_contents_forward,
    shrink_to_line_bounds,
    join_selections_space,
    remove_selections,
    toggle_comments,
    extend_char_left,
    extend_char_right,
    extend_visual_line_down,
    extend_visual_line_up,
    extend_next_word_start,
    extend_next_long_word_start,
    extend_prev_word_start,
    extend_prev_long_word_start,
    extend_next_word_end,
    extend_next_long_word_end,
    extend_to_line_start,
    extend_to_first_nonwhitespace,
    extend_search_next,
    extend_search_prev,
    extend_prev_long_word_end,
    extend_prev_word_end,
    extend_next_char,
    extend_prev_char,
    extend_till_char,
    extend_till_prev_char,
    select_textobject_around,
    select_textobject_inner,
    extend_line_up,
    extend_line_down,
    extend_to_line_end,
    extend_to_file_start,
    extend_to_last_line,
    extend_to_column,
    move_char_left,
    move_char_right,
    move_visual_line_down,
    move_visual_line_up,
    move_next_word_start,
    move_prev_word_start,
    move_next_word_end,
    move_next_long_word_start,
    move_prev_long_word_start,
    move_next_long_word_end,
    find_next_char,
    find_prev_char,
    find_till_char,
    till_prev_char,
    search,
    rsearch,
    search_next,
    search_prev,
    delete_selection,
    delete_selection_noyank,
    change_selection,
    change_selection_noyank,
    yank,
    paste_after,
    paste_before,
    replace_with_yanked,
    replace,
    switch_case,
    switch_to_lowercase,
    switch_to_uppercase,
    indent,
    unindent,
    undo,
    redo,
    goto_file_start,
    goto_last_line,
    goto_line_start,
    goto_line_end,
    goto_first_nonwhitespace,
    goto_line,
    goto_column,
    goto_window_top,
    goto_window_center,
    goto_window_bottom,
    goto_last_modification,
    move_line_up,
    move_line_down,
    page_up,
    page_down,
    page_cursor_half_up,
    page_cursor_half_down,
    align_view_top,
    align_view_center,
    align_view_bottom,
    scroll_up,
    scroll_down,
    smart_tab,
    insert_newline,
    delete_char_backward,
    delete_char_forward,
    delete_word_backward,
    delete_word_forward,
    kill_to_line_start,
    kill_to_line_end,
    insert_register,
    match_brackets,
    surround_add,
    surround_delete,
    surround_replace,
    add_newline_above,
    add_newline_below,
    increment,
    decrement,
    search_selection,
    search_selection_detect_word_boundaries,
    repeat_last_motion,
    select_register,
    goto_definition,
    goto_declaration,
    goto_type_definition,
    goto_reference,
    goto_implementation,
    goto_next_diag,
    goto_prev_diag,
    hover,
    completion,
    signature_help,
    rename_symbol,
    code_action,
    symbol_picker,
    workspace_symbol_picker,
    global_search,
    file_picker,
    file_explorer,
    command_palette,
    goto_next_buffer,
    goto_previous_buffer,
    goto_file,
    jump_forward,
    jump_backward,
    save_selection,
    jump_view_left,
    jump_view_right,
    jump_view_up,
    jump_view_down,
    hsplit,
    vsplit,
    rotate_view,
    wclose,
    insert_tab,
    commit_undo_checkpoint,
    toggle_line_comments,
    toggle_block_comments,
    record_macro,
    replay_macro,
    yank_to_clipboard,
    yank_to_primary_clipboard,
    yank_joined,
    yank_joined_to_clipboard,
    yank_joined_to_primary_clipboard,
    yank_main_selection_to_clipboard,
    yank_main_selection_to_primary_clipboard,
    replace_selections_with_clipboard,
    replace_selections_with_primary_clipboard,
    paste_clipboard_after,
    paste_clipboard_before,
    paste_primary_clipboard_after,
    paste_primary_clipboard_before,
    rotate_selections_first,
    rotate_selections_last,
    reverse_selection_contents,
    move_prev_word_end,
    move_prev_long_word_end,
    goto_line_end_newline,
    extend_line,
    extend_line_above,
    select_line_above,
    select_line_below,
    move_next_sub_word_start,
    move_next_sub_word_end,
    move_prev_sub_word_start,
    move_prev_sub_word_end,
    extend_next_sub_word_start,
    extend_next_sub_word_end,
    extend_prev_sub_word_start,
    extend_prev_sub_word_end,
    goto_file_end,
    extend_to_file_end,
    extend_to_line_end_newline,
    goto_next_paragraph,
    goto_prev_paragraph,
    goto_word,
    half_page_up,
    half_page_down,
    page_cursor_up,
    page_cursor_down,
    align_view_middle,
    swap_view_left,
    swap_view_right,
    swap_view_up,
    swap_view_down,
    rotate_view_reverse,
    hsplit_new,
    vsplit_new,
    wonly,
    goto_file_hsplit,
    goto_file_vsplit,
    make_search_word_bounded,
    copy_between_registers,
    earlier,
    later,
    goto_next_tabstop,
    goto_prev_tabstop,
    @"suspend",
    no_op,
    goto_first_diag,
    goto_last_diag,
    goto_next_change,
    goto_prev_change,
    goto_first_change,
    goto_last_change,
    move_parent_node_end,
    move_parent_node_start,
    extend_parent_node_end,
    extend_parent_node_start,
    select_next_sibling,
    select_prev_sibling,
    select_all_siblings,
    select_all_children,
    goto_next_function,
    goto_prev_function,
    goto_next_class,
    goto_prev_class,
    goto_next_parameter,
    goto_prev_parameter,
    goto_next_comment,
    goto_prev_comment,
    goto_next_test,
    goto_prev_test,
    goto_next_entry,
    goto_prev_entry,
    file_picker_in_current_buffer_directory,
    file_picker_in_current_directory,
    file_explorer_in_current_buffer_directory,
    file_explorer_in_current_directory,
    buffer_picker,
    jumplist_picker,
    changed_file_picker,
    select_references_to_symbol_under_cursor,
    diagnostics_picker,
    last_picker,
    goto_last_accessed_file,
    goto_last_modified_file,
    transpose_view,
    shell_pipe,
    shell_pipe_to,
    shell_insert_output,
    shell_append_output,
    shell_keep_pipe,
    extend_to_word,
    expand_selection,
    shrink_selection,
    workspace_diagnostics_picker,

    pub fn label(self: Command) []const u8 {
        return switch (self) {
            .extend_line => "Select current line, if already selected, extend to another line based on the anchor",
            .extend_line_above => "Select current line, if already selected, extend to previous line",
            .select_line_above => "Select current line, if already selected, extend or shrink line above based on the anchor",
            .select_line_below => "Select current line, if already selected, extend or shrink line below based on the anchor",
            .move_next_sub_word_start => "Move to start of next sub word",
            .move_next_sub_word_end => "Move to end of next sub word",
            .move_prev_sub_word_start => "Move to start of previous sub word",
            .move_prev_sub_word_end => "Move to end of previous sub word",
            .extend_next_sub_word_start => "Extend to start of next sub word",
            .extend_next_sub_word_end => "Extend to end of next sub word",
            .extend_prev_sub_word_start => "Extend to start of previous sub word",
            .extend_prev_sub_word_end => "Extend to end of prev sub word",
            .goto_file_end => "Goto file end",
            .extend_to_file_end => "Extend to file end",
            .extend_to_line_end_newline => "Extend to line end",
            .goto_next_paragraph => "Goto next paragraph",
            .goto_prev_paragraph => "Goto previous paragraph",
            .goto_word => "Show Focus Hints",
            .half_page_up => "Move half page up",
            .half_page_down => "Move half page down",
            .page_cursor_up => "Move page and cursor up",
            .page_cursor_down => "Move page and cursor down",
            .align_view_middle => "Align view middle",
            .swap_view_left => "Swap with left split",
            .swap_view_right => "Swap with right split",
            .swap_view_up => "Swap with split above",
            .swap_view_down => "Swap with split below",
            .rotate_view_reverse => "Goto previous window",
            .hsplit_new => "Horizontal bottom split scratch buffer",
            .vsplit_new => "Vertical right split scratch buffer",
            .wonly => "Close windows except current",
            .goto_file_hsplit => "Goto files in selections (hsplit)",
            .goto_file_vsplit => "Goto files in selections (vsplit)",
            .make_search_word_bounded => "Modify current search to make it word bounded",
            .copy_between_registers => "Copy between two registers",
            .earlier => "Move backward in history",
            .later => "Move forward in history",
            .goto_next_tabstop => "Goto next snippet placeholder",
            .goto_prev_tabstop => "Goto next snippet placeholder",
            .@"suspend" => "Suspend and return to shell",
            .no_op => "Do nothing",
            .goto_first_diag => "Goto first diagnostic",
            .goto_last_diag => "Goto last diagnostic",
            .goto_next_change => "Goto next change",
            .goto_prev_change => "Goto previous change",
            .goto_first_change => "Goto first change",
            .goto_last_change => "Goto last change",
            .move_parent_node_end => "Move to end of the parent node",
            .move_parent_node_start => "Move to beginning of the parent node",
            .extend_parent_node_end => "Extend to end of the parent node",
            .extend_parent_node_start => "Extend to beginning of the parent node",
            .select_next_sibling => "Select next sibling in the syntax tree",
            .select_prev_sibling => "Select previous sibling the in syntax tree",
            .select_all_siblings => "Select all siblings of the current node",
            .select_all_children => "Select all children of the current node",
            .goto_next_function => "Goto next function",
            .goto_prev_function => "Goto previous function",
            .goto_next_class => "Goto next type definition",
            .goto_prev_class => "Goto previous type definition",
            .goto_next_parameter => "Goto next parameter",
            .goto_prev_parameter => "Goto previous parameter",
            .goto_next_comment => "Goto next comment",
            .goto_prev_comment => "Goto previous comment",
            .goto_next_test => "Goto next test",
            .goto_prev_test => "Goto previous test",
            .goto_next_entry => "Goto next pairing",
            .goto_prev_entry => "Goto previous pairing",
            .file_picker_in_current_buffer_directory => "Open file picker at current buffer's directory",
            .file_picker_in_current_directory => "Open file picker at current working directory",
            .file_explorer_in_current_buffer_directory => "Open file explorer at current buffer's directory",
            .file_explorer_in_current_directory => "Open file explorer at current working directory",
            .buffer_picker => "Open buffer picker",
            .jumplist_picker => "Open jumplist picker",
            .changed_file_picker => "Open changed file picker",
            .select_references_to_symbol_under_cursor => "Select symbol references",
            .diagnostics_picker => "Open diagnostic picker",
            .last_picker => "Open last picker",
            .goto_last_accessed_file => "Goto last accessed file",
            .goto_last_modified_file => "Goto last modified file",
            .transpose_view => "Transpose splits",
            .shell_pipe => "Pipe selections through shell command",
            .shell_pipe_to => "Pipe selections into shell command ignoring output",
            .shell_insert_output => "Insert shell command output before selections",
            .shell_append_output => "Append shell command output after selections",
            .shell_keep_pipe => "Filter selections with shell predicate",
            .extend_to_word => "Extend to a word hint",
            .expand_selection => "Expand selection to parent syntax node",
            .shrink_selection => "Shrink selection to previously expanded syntax node",
            .workspace_diagnostics_picker => "Open workspace diagnostic picker",
            .hover => "Show docs for item under cursor",
            .completion => "Invoke completion popup",
            .signature_help => "Show signature help",
            .rename_symbol => "Rename symbol",
            .code_action => "Perform code action",
            .symbol_picker => "Open symbol picker",
            .workspace_symbol_picker => "Open workspace symbol picker",
            .global_search => "Global search in workspace folder",
            .file_picker => "Open file picker",
            .file_explorer => "Open file explorer in workspace root",
            .command_palette => "Open command palette",
            .goto_next_buffer => "Goto next buffer",
            .goto_previous_buffer => "Goto previous buffer",
            .goto_file => "Goto files/URLs in selections",
            .jump_forward => "Jump forward on jumplist",
            .jump_backward => "Jump backward on jumplist",
            .save_selection => "Save current selection to jumplist",
            .jump_view_left => "Jump to left split",
            .jump_view_right => "Jump to right split",
            .jump_view_up => "Jump to split above",
            .jump_view_down => "Jump to split below",
            .hsplit => "Horizontal bottom split",
            .vsplit => "Vertical right split",
            .rotate_view => "Goto next window",
            .wclose => "Close window",
            .insert_tab => "Insert tab char",
            .commit_undo_checkpoint => "Commit changes to new checkpoint",
            .toggle_line_comments => "Line comment/uncomment selections",
            .toggle_block_comments => "Block comment/uncomment selections",
            .record_macro => "Record macro",
            .replay_macro => "Replay macro",
            .yank_to_clipboard => "Yank selections to clipboard",
            .yank_to_primary_clipboard => "Yank selections to primary clipboard",
            .yank_joined => "Join and yank selections",
            .yank_joined_to_clipboard => "Join and yank selections to clipboard",
            .yank_joined_to_primary_clipboard => "Join and yank selections to primary clipboard",
            .yank_main_selection_to_clipboard => "Yank main selection to clipboard",
            .yank_main_selection_to_primary_clipboard => "Yank main selection to primary clipboard",
            .replace_selections_with_clipboard => "Replace selections by clipboard content",
            .replace_selections_with_primary_clipboard => "Replace selections by primary clipboard",
            .paste_clipboard_after => "Paste clipboard after selections",
            .paste_clipboard_before => "Paste clipboard before selections",
            .paste_primary_clipboard_after => "Paste primary clipboard after selections",
            .paste_primary_clipboard_before => "Paste primary clipboard before selections",
            .rotate_selections_first => "Make the first selection your primary one",
            .rotate_selections_last => "Make the last selection your primary one",
            .reverse_selection_contents => "Reverse selections contents",
            .move_prev_word_end => "Move to end of previous word",
            .move_prev_long_word_end => "Move to end of previous long word",
            .goto_line_end_newline => "Goto newline at line end",
            .move_char_left => "Move left",
            .move_char_right => "Move right",
            .move_visual_line_down => "Move down",
            .move_visual_line_up => "Move up",
            .move_next_word_start => "Move to start of next word",
            .move_prev_word_start => "Move to start of previous word",
            .move_next_word_end => "Move to end of next word",
            .move_next_long_word_start => "Move to start of next long word",
            .move_prev_long_word_start => "Move to start of previous long word",
            .move_next_long_word_end => "Move to end of next long word",
            .find_next_char => "Move to next occurrence of char",
            .find_prev_char => "Move to previous occurrence of char",
            .find_till_char => "Move till next occurrence of char",
            .till_prev_char => "Move till previous occurrence of char",
            .search => "Search for regex pattern",
            .rsearch => "Reverse search for regex pattern",
            .search_next => "Select next search match",
            .search_prev => "Select previous search match",
            .delete_selection => "Delete selection",
            .delete_selection_noyank => "Delete selection without yanking",
            .change_selection => "Change selection",
            .change_selection_noyank => "Change selection without yanking",
            .yank => "Yank selection",
            .paste_after => "Paste after selection",
            .paste_before => "Paste before selection",
            .replace_with_yanked => "Replace with yanked text",
            .replace => "Replace with new char",
            .switch_case => "Switch (toggle) case",
            .switch_to_lowercase => "Switch to lowercase",
            .switch_to_uppercase => "Switch to uppercase",
            .indent => "Indent selection",
            .unindent => "Unindent selection",
            .undo => "Undo change",
            .redo => "Redo change",
            .goto_file_start => "Goto line number <n> else file start",
            .goto_last_line => "Goto last line",
            .goto_line_start => "Goto line start",
            .goto_line_end => "Goto line end",
            .goto_first_nonwhitespace => "Goto first non-blank in line",
            .goto_line => "Goto line",
            .goto_column => "Goto column",
            .goto_window_top => "Goto window top",
            .goto_window_center => "Goto window center",
            .goto_window_bottom => "Goto window bottom",
            .goto_last_modification => "Goto last modification",
            .move_line_up => "Move up",
            .move_line_down => "Move down",
            .page_up => "Move page up",
            .page_down => "Move page down",
            .page_cursor_half_up => "Move page and cursor half up",
            .page_cursor_half_down => "Move page and cursor half down",
            .align_view_top => "Align view top",
            .align_view_center => "Align view center",
            .align_view_bottom => "Align view bottom",
            .scroll_up => "Scroll view up",
            .scroll_down => "Scroll view down",
            .smart_tab => "Insert tab if all cursors have all whitespace to their left; otherwise, run a separate command.",
            .insert_newline => "Insert newline char",
            .delete_char_backward => "Delete previous char",
            .delete_char_forward => "Delete next char",
            .delete_word_backward => "Delete previous word",
            .delete_word_forward => "Delete next word",
            .kill_to_line_start => "Delete till start of line",
            .kill_to_line_end => "Delete till end of line",
            .insert_register => "Insert register",
            .match_brackets => "Goto matching bracket",
            .surround_add => "Surround add",
            .surround_delete => "Surround delete",
            .surround_replace => "Surround replace",
            .add_newline_above => "Add newline above",
            .add_newline_below => "Add newline below",
            .increment => "Increment item under cursor",
            .decrement => "Decrement item under cursor",
            .search_selection => "Use current selection as search pattern",
            .search_selection_detect_word_boundaries => "Use current selection as the search pattern, automatically wrapping with `\\b` on word boundaries",
            .repeat_last_motion => "Repeat last motion",
            .select_register => "Select register",
            .goto_definition => "Goto definition",
            .goto_declaration => "Goto declaration",
            .goto_type_definition => "Goto type definition",
            .goto_reference => "Goto references",
            .goto_implementation => "Goto implementation",
            .goto_next_diag => "Goto next diagnostic",
            .goto_prev_diag => "Goto previous diagnostic",
            .normal_mode => "Enter normal mode",
            .select_mode => "Enter selection extend mode",
            .exit_select_mode => "Exit selection mode",
            .command_mode => "Enter command mode",
            .insert_mode => "Insert before selection",
            .append_mode => "Append after selection",
            .insert_at_line_start => "Insert at start of line",
            .insert_at_line_end => "Insert at end of line",
            .open_below => "Open new line below selection",
            .open_above => "Open new line above selection",
            .select_regex => "Select all regex matches inside selections",
            .split_selection => "Split selections on regex matches",
            .align_selections => "Align selections in column",
            .trim_selections => "Trim whitespace from selections",
            .collapse_selection => "Collapse selection into single cursor",
            .keep_primary_selection => "Keep primary selection",
            .copy_selection_on_next_line => "Copy selection on next line",
            .rotate_selections_backward => "Rotate selections backward",
            .rotate_selections_forward => "Rotate selections forward",
            .select_all => "Select whole document",
            .extend_line_below => "Select current line, if already selected, extend to next line",
            .extend_to_line_bounds => "Extend selection to line bounds",
            .join_selections => "Join lines inside selection",
            .keep_selections => "Keep selections matching regex",
            .format_selections => "Format selection",
            .split_selection_on_newline => "Split selection on newlines",
            .merge_selections => "Merge selections",
            .merge_consecutive_selections => "Merge consecutive selections",
            .flip_selections => "Flip selection cursor and anchor",
            .ensure_selections_forward => "Ensure all selections face forward",
            .remove_primary_selection => "Remove primary selection",
            .copy_selection_on_prev_line => "Copy selection on previous line",
            .rotate_selection_contents_backward => "Rotate selections contents backward",
            .rotate_selection_contents_forward => "Rotate selection contents forward",
            .shrink_to_line_bounds => "Shrink selection to line bounds",
            .join_selections_space => "Join lines inside selection and select spaces",
            .remove_selections => "Remove selections matching regex",
            .toggle_comments => "Comment/uncomment selections",
            .extend_char_left => "Extend left",
            .extend_char_right => "Extend right",
            .extend_visual_line_down => "Extend down",
            .extend_visual_line_up => "Extend up",
            .extend_next_word_start => "Extend to start of next word",
            .extend_next_long_word_start => "Extend to start of next long word",
            .extend_prev_word_start => "Extend to start of previous word",
            .extend_prev_long_word_start => "Extend to start of previous long word",
            .extend_next_word_end => "Extend to end of next word",
            .extend_next_long_word_end => "Extend to end of next long word",
            .extend_to_line_start => "Extend to line start",
            .extend_to_first_nonwhitespace => "Extend to first non-blank in line",
            .extend_search_next => "Add next search match to selection",
            .extend_search_prev => "Add previous search match to selection",
            .extend_prev_long_word_end => "Extend to end of prev long word",
            .extend_prev_word_end => "Extend to end of previous word",
            .extend_next_char => "Extend to next occurrence of char",
            .extend_prev_char => "Extend to previous occurrence of char",
            .extend_till_char => "Extend till next occurrence of char",
            .extend_till_prev_char => "Extend till previous occurrence of char",
            .select_textobject_around => "Select around object",
            .select_textobject_inner => "Select inside object",
            .extend_line_up => "Extend up",
            .extend_line_down => "Extend down",
            .extend_to_line_end => "Extend to line end",
            .extend_to_file_start => "Extend to line number <n> else file start",
            .extend_to_last_line => "Extend to last line",
            .extend_to_column => "Extend to column",
        };
    }
};

pub const Mode = enum {
    normal,
    select,
    insert,
    goto_mode,
    match_mode,
    view_mode,
    window_mode,
    space_mode,
    left_bracket_mode,
    right_bracket_mode,
    command_line,
    search_forward,
    search_backward,
    select_regex,
    split_regex,
    keep_selections,
    remove_selections,
    surround_add,
    surround_delete,
    surround_replace,
};

const CaseMode = enum { smart, ignore, sensitive };

/// The command that entered insert mode. Helix's `.` replays this command
/// before replaying the typed insert events.
const InsertEntry = enum {
    insert,
    append,
    line_start,
    line_end,
    open_above,
    open_below,
    change,
};

const Find = struct { char: u21, forward: bool, till: bool, extend: bool = false };
const FindMotion = struct { find: Find, count: usize, extend: bool };
const LastMotion = union(enum) {
    find: FindMotion,
    bracket_next,
    bracket_prev,
};
const MacroStep = union(enum) { event: KeyInputEvent, command: Command };

const RegisterEntry = struct {
    text: []u8,
};

const Register = struct {
    allocator: std.mem.Allocator,
    entries: ArrayList(RegisterEntry),

    fn init(allocator: Allocator) Register {
        return .{ .allocator = allocator, .entries = .empty };
    }

    fn deinit(self: *Register, allocator: Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry.text);
        self.entries.deinit(self.allocator);
    }

    fn clear(self: *Register, allocator: Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry.text);
        self.entries.clearRetainingCapacity();
    }

    fn set(self: *Register, allocator: Allocator, entries: []const RegisterEntry) !void {
        self.clear(allocator);
        for (entries) |entry| {
            const copy = try allocator.dupe(u8, entry.text);
            errdefer allocator.free(copy);
            try self.entries.append(self.allocator, .{ .text = copy });
        }
    }

    fn clone(self: *const Register, allocator: Allocator) !Register {
        var copy = Register.init(allocator);
        errdefer copy.deinit(allocator);
        for (self.entries.items) |entry| {
            const text = try allocator.dupe(u8, entry.text);
            errdefer allocator.free(text);
            try copy.entries.append(copy.allocator, .{ .text = text });
        }
        return copy;
    }
};

/// Helix's `*`/`+` registers. Upstream resolves `+` to the system clipboard
/// and `*` to the primary selection; a terminal exposes one clipboard, so both
/// use the host clipboard service.
fn isSystemRegister(name: u8) bool {
    return name == '+' or name == '*';
}

fn hasTrailingLineEnding(text: []const u8) bool {
    return std.mem.endsWith(u8, text, "\n") or std.mem.endsWith(u8, text, "\r");
}

/// Whether `contents` is the fragments of `register` joined by LF, which is
/// how `writeSystemRegister` stored them.
fn registerMatchesContents(register: *const Register, contents: []const u8) bool {
    var remaining = contents;
    for (register.entries.items, 0..) |entry, index| {
        if (index > 0) {
            if (remaining.len == 0 or remaining[0] != '\n') return false;
            remaining = remaining[1..];
        }
        if (!std.mem.startsWith(u8, remaining, entry.text)) return false;
        remaining = remaining[entry.text.len..];
    }
    return remaining.len == 0;
}

pub const Registers = struct {
    allocator: Allocator,
    unnamed: Register,
    named: std.AutoHashMap(u8, Register),
    last_picker: ?Command = null,

    pub fn init(allocator: Allocator) Registers {
        return .{
            .allocator = allocator,
            .unnamed = Register.init(allocator),
            .named = std.AutoHashMap(u8, Register).init(allocator),
        };
    }

    pub fn deinit(self: *Registers) void {
        self.unnamed.deinit(self.allocator);
        var iterator = self.named.valueIterator();
        while (iterator.next()) |register| register.deinit(self.allocator);
        self.named.deinit();
    }

    fn set(self: *Registers, name: u8, entries: []const RegisterEntry) !void {
        if (name == '_') return;
        if (name == 0 or name == '"') {
            try self.unnamed.set(self.allocator, entries);
            return;
        }
        const entry = try self.named.getOrPut(name);
        if (!entry.found_existing) entry.value_ptr.* = Register.init(self.allocator);
        try entry.value_ptr.set(self.allocator, entries);
    }

    fn get(self: *Registers, name: u8) ?*const Register {
        if (name == '_') return null;
        if (name == 0 or name == '"') return &self.unnamed;
        if (self.named.getPtr(name)) |register| return register;
        return null;
    }
};

const SurroundKind = enum { add, delete, replace };
const SurroundState = struct {
    kind: SurroundKind,
    stage: u2 = 0,
    first: ?u8 = null,
    count: usize = 1,
};

const PendingEdit = struct {
    reverse_selection: bool = false,
    range: Range,
    text: []const u8,
};

const EditOutcome = enum { cursor_start, cursor_end, inserted_range };

// Helix keymap/default.rs, Space node in display order. Keep the newer
// '.' spelling and support the pinned 25.07.1 'E' as a compatibility alias.
// Only workbench bindings can be registered on non-text previews.
pub const SpaceBinding = struct {
    key: u8,
    command: ?Command = null, // null enters the Window keymap
    preview: bool = false,
    alt: bool = false,
    alias: ?u8 = null,

    pub fn availableWithoutBuffer(self: SpaceBinding) bool {
        return self.command == null or (self.preview and self.command != .file_explorer_in_current_buffer_directory and self.command != .file_picker_in_current_buffer_directory);
    }
};

pub const space_bindings = [_]SpaceBinding{
    .{ .key = 'f', .command = .file_picker, .preview = true },
    .{ .key = 'F', .command = .file_picker_in_current_directory, .preview = true },
    .{ .key = 'e', .command = .file_explorer, .preview = true },
    .{ .key = '.', .command = .file_explorer_in_current_buffer_directory, .preview = true, .alias = 'E' },
    .{ .key = 'b', .command = .buffer_picker, .preview = true },
    .{ .key = 'j', .command = .jumplist_picker, .preview = true },
    .{ .key = 's', .command = .symbol_picker },
    .{ .key = 'S', .command = .workspace_symbol_picker, .preview = true },
    .{ .key = 'd', .command = .diagnostics_picker },
    .{ .key = 'D', .command = .workspace_diagnostics_picker, .preview = true },
    .{ .key = 'g', .command = .changed_file_picker, .preview = true },
    .{ .key = 'a', .command = .code_action },
    .{ .key = '\'', .command = .last_picker, .preview = true },
    .{ .key = 'w' },
    .{ .key = 'y', .command = .yank_to_clipboard },
    .{ .key = 'Y', .command = .yank_main_selection_to_clipboard },
    .{ .key = 'p', .command = .paste_clipboard_after },
    .{ .key = 'P', .command = .paste_clipboard_before },
    .{ .key = 'R', .command = .replace_selections_with_clipboard },
    .{ .key = '/', .command = .global_search, .preview = true },
    .{ .key = 'k', .command = .hover },
    .{ .key = 'r', .command = .rename_symbol },
    .{ .key = 'h', .command = .select_references_to_symbol_under_cursor },
    .{ .key = 'c', .command = .toggle_comments },
    .{ .key = 'C', .command = .toggle_block_comments },
    .{ .key = 'c', .command = .toggle_line_comments, .alt = true },
    .{ .key = '?', .command = .command_palette, .preview = true },
};

const KeyCommand = struct { u8, Command };
// Helix keymap/default.rs in infobox order. View and sticky View share
// their bindings. Only list the keys handled by this engine.
pub const match_bindings = [_]KeyCommand{
    .{ 'm', .match_brackets },
    .{ 's', .surround_add },
    .{ 'r', .surround_replace },
    .{ 'd', .surround_delete },
    .{ 'a', .select_textobject_around },
    .{ 'i', .select_textobject_inner },
};

const BracketBinding = struct { key: u8, left: Command, right: Command };
pub const bracket_bindings = [_]BracketBinding{
    .{ .key = 'd', .left = .goto_prev_diag, .right = .goto_next_diag },
    .{ .key = 'D', .left = .goto_first_diag, .right = .goto_last_diag },
    .{ .key = 'g', .left = .goto_prev_change, .right = .goto_next_change },
    .{ .key = 'G', .left = .goto_first_change, .right = .goto_last_change },
    .{ .key = 'f', .left = .goto_prev_function, .right = .goto_next_function },
    .{ .key = 't', .left = .goto_prev_class, .right = .goto_next_class },
    .{ .key = 'a', .left = .goto_prev_parameter, .right = .goto_next_parameter },
    .{ .key = 'c', .left = .goto_prev_comment, .right = .goto_next_comment },
    .{ .key = 'e', .left = .goto_prev_entry, .right = .goto_next_entry },
    .{ .key = 'T', .left = .goto_prev_test, .right = .goto_next_test },
    .{ .key = 'p', .left = .goto_prev_paragraph, .right = .goto_next_paragraph },
    .{ .key = ' ', .left = .add_newline_above, .right = .add_newline_below },
};

pub const ViewKey = union(enum) {
    char: u8,
    ctrl: u8,
    backspace,

    fn matches(self: ViewKey, event: *const KeyInputEvent) bool {
        return switch (self) {
            .char => |ch| event.key == .char and !event.mods.ctrl and event.key.char == ch,
            .ctrl => |ch| event.key == .char and event.mods.ctrl and event.key.char == ch,
            .backspace => event.key == .backspace,
        };
    }
};
const ViewBinding = struct { key: ViewKey, alias: ?ViewKey = null, command: Command };
pub const view_bindings = [_]ViewBinding{
    .{ .key = .{ .char = 'z' }, .alias = .{ .char = 'c' }, .command = .align_view_center },
    .{ .key = .{ .char = 't' }, .command = .align_view_top },
    .{ .key = .{ .char = 'b' }, .command = .align_view_bottom },
    .{ .key = .{ .char = 'm' }, .command = .align_view_middle },
    .{ .key = .{ .char = 'k' }, .command = .scroll_up },
    .{ .key = .{ .char = 'j' }, .command = .scroll_down },
    .{ .key = .{ .ctrl = 'b' }, .command = .page_up },
    .{ .key = .{ .ctrl = 'f' }, .command = .page_down },
    .{ .key = .{ .ctrl = 'u' }, .alias = .backspace, .command = .page_cursor_half_up },
    .{ .key = .{ .ctrl = 'd' }, .alias = .{ .char = ' ' }, .command = .page_cursor_half_down },
};

pub const window_files = [_]KeyCommand{
    .{ 'f', .goto_file_hsplit },
    .{ 'F', .goto_file_vsplit },
};

pub const goto_workbench_keys = [_]KeyCommand{
    .{ 'a', .goto_last_accessed_file },
    .{ 'm', .goto_last_modified_file },
};

// Helix keymap/default.rs merges Select's six overrides into Normal's
// Goto node. Keep the preview bindings shared and Minecode's gv at the end.
const GotoBinding = struct {
    key: u8,
    normal: ?Command,
    select: ?Command = null,

    pub fn command(self: GotoBinding, extend: bool) ?Command {
        return if (extend) self.select orelse self.normal else self.normal;
    }
};

pub const goto_bindings = blk: {
    const tabs = keymap.tabBindings(.helix);
    var shared: [goto_workbench_keys.len + tabs.len]GotoBinding = undefined;
    for (goto_workbench_keys, 0..) |entry, i| shared[i] = .{ .key = entry[0], .normal = entry[1] };
    for (tabs, goto_workbench_keys.len..) |entry, i| shared[i] = .{
        .key = @intCast(entry[0]),
        .normal = if (entry[1] == 1) .goto_next_buffer else .goto_previous_buffer,
    };
    break :blk [_]GotoBinding{
        .{ .key = 'g', .normal = .goto_file_start, .select = .extend_to_file_start },
        .{ .key = '|', .normal = .goto_column, .select = .extend_to_column },
        .{ .key = keymap.helix_end, .normal = .goto_last_line, .select = .extend_to_last_line },
        .{ .key = 'f', .normal = .goto_file },
        .{ .key = 'h', .normal = .goto_line_start },
        .{ .key = 'l', .normal = .goto_line_end },
        .{ .key = 's', .normal = .goto_first_nonwhitespace },
        .{ .key = 'd', .normal = .goto_definition },
        .{ .key = 'D', .normal = .goto_declaration },
        .{ .key = 'y', .normal = .goto_type_definition },
        .{ .key = 'r', .normal = .goto_reference },
        .{ .key = 'i', .normal = .goto_implementation },
        .{ .key = 't', .normal = .goto_window_top },
        .{ .key = 'c', .normal = .goto_window_center },
        .{ .key = 'b', .normal = .goto_window_bottom },
    } ++ shared ++ [_]GotoBinding{
        .{ .key = 'k', .normal = .move_line_up, .select = .extend_line_up },
        .{ .key = 'j', .normal = .move_line_down, .select = .extend_line_down },
        .{ .key = '.', .normal = .goto_last_modification },
        .{ .key = 'w', .normal = .goto_word, .select = .extend_to_word },
        .{ .key = 'v', .normal = null },
    };
};

fn commandForKey(keys: []const KeyCommand, char: u21) ?Command {
    for (keys) |entry| if (entry[0] == char) return entry[1];
    return null;
}

pub const HelixEngine = struct {
    allocator: Allocator,
    editor: ITextEditor,
    /// Closing a tab or navigating to another virtualized diff can release
    /// the source editor synchronously. Skip post-key reconciliation there.
    editor_closed: bool = false,
    window: IWindowService,
    commands: ICommandService,
    history: ?modal_host.IHistoryService = null,
    /// System clipboard used by the `+`/`*` registers. Null when the host
    /// offers no clipboard service; the internal registers keep working.
    clipboard: ?clipboard.IClipboardService = null,
    mode: Mode = .normal,
    /// The mode a minor mode returns to; set when a minor mode is entered.
    minor_select: bool = false,
    /// `Z` enters Helix's sticky view mode: view commands stay in that mode
    /// until Escape instead of returning after one command like `z`.
    sticky_view: bool = false,
    /// Whether a prompt was entered from select mode.
    prompt_select: bool = false,
    shell_prompt: ?Command = null,
    count: usize = 0,
    count_active: bool = false,
    waiting_register: bool = false,
    register_copy: union(enum) { idle, source, destination: Register } = .idle,
    selected_register: ?u8 = null,
    pending_replace: bool = false,
    pending_insert_register: bool = false,
    pending_find: ?Find = null,
    pending_structure: ?*structure.Request = null,
    structure_message: ?[]const u8 = null,
    on_structure_message: ?struct { context: *anyopaque, show: *const fn (*anyopaque, []const u8) void } = null,
    expansion_version: u32 = 0,
    expansions: std.ArrayList([]Selection) = .empty,
    pending_text_object: ?bool = null,
    surround: ?SurroundState = null,
    last_motion: ?LastMotion = null,
    command_line: CommandLine,
    last_search: std.ArrayList(u8),
    search_is_regex: bool = true,
    case_mode: CaseMode = .smart,
    /// Remembered target column for repeated vertical moves. Mirrors Helix's
    /// per-range `old_visual_position`: crossing a shorter line clamps the
    /// caret but keeps the column for the next vertical move.
    desired_column: ?usize = null,
    /// Helix's canonical selection set. The editor only stores the rendered
    /// projection: the caret sits on the block cursor (`Range::cursor`) and a
    /// forward selection ends before that cell, as Helix paints it. Commands
    /// read and write these raw anchor/head ranges, matching
    /// `Document::selection` in Helix.
    selections: std.ArrayList(Selection),
    /// The editor selections produced by projecting `selections`. They are
    /// compared when an external action (pointer, undo, command) changes the
    /// editor's cursor state.
    projected: std.ArrayList(Selection),
    /// Helix ui::raw_regex_prompt saves the ranges and viewport once, before
    /// any edits. Each update and validation operates on these same ranges.
    prompt_origin: ?struct { selections: []Selection, top: usize } = null,
    last_selections: std.ArrayList(Selection),
    last_insert_text: std.ArrayList(u8),
    insert_buffer: std.ArrayList(u8),
    insert_segment: ?InsertSegment = null,
    insert_content_listener: ?usize = null,
    insert_content_will_dispose: ?usize = null,
    insert_content_model: ?*TextModel = null,
    /// Helix insert-mode ranges while an insert session is active. They are
    /// mapped through the typed edits so Esc can produce the same selection
    /// the reference produces (Helix `Document::selections`).
    insert_ranges: ArrayList(helixSelection.Range),
    /// Whether Esc restores the cursor one grapheme to the left. Only
    /// Helix's `append_mode` (`a`) does that.
    insert_restore_cursor: bool = false,
    /// Command that most recently entered insert mode, replayed by `.`.
    /// Null until an insert command has run, so `.` is a no-op at startup.
    last_insert_entry: ?InsertEntry = null,
    insert_group: bool = false,
    registers: *Registers,
    owns_registers: bool = false,
    macros: [27]?ArrayList(MacroStep) = @splat(null),
    macro_recording: ?usize = null,
    macro_active: [27]bool = @splat(false),
    replaying: bool = false,
    pending_buf: [96]u8 = undefined,

    const InsertSegment = struct {
        model_start: usize,
        buffer_start: usize,
    };

    pub fn init(
        allocator: Allocator,
        editor: ITextEditor,
        window: IWindowService,
        commands: ICommandService,
        shared_registers: ?*Registers,
    ) !*HelixEngine {
        const self = try allocator.create(HelixEngine);
        errdefer allocator.destroy(self);
        const registers = if (shared_registers) |shared| shared else blk: {
            const owned = try allocator.create(Registers);
            owned.* = Registers.init(allocator);
            break :blk owned;
        };
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .window = window,
            .commands = commands,
            .command_line = CommandLine.init(allocator),
            .last_search = .empty,
            .last_selections = .empty,
            .selections = .empty,
            .projected = .empty,
            .last_insert_text = .empty,
            .insert_buffer = .empty,
            .insert_ranges = .empty,
            .registers = registers,
            .owns_registers = shared_registers == null,
        };
        // Adopt the editor's opening selection as the initial Helix range.
        try self.syncStoreFromEditorIfNeeded();
        return self;
    }

    pub fn deinit(self: *HelixEngine) void {
        // The owner closes any open editor undo group before destroying the
        // editor; deinit must not touch an editor that may already be gone.
        self.stopInsertTracking();
        self.cancelStructure();
        self.clearExpansions();
        self.expansions.deinit(self.allocator);
        self.command_line.input.deinit();
        self.cancelRegisterCopy();
        self.last_search.deinit(self.allocator);
        self.freePromptOrigin();
        self.last_selections.deinit(self.allocator);
        self.selections.deinit(self.allocator);
        self.projected.deinit(self.allocator);
        self.last_insert_text.deinit(self.allocator);
        self.insert_buffer.deinit(self.allocator);
        self.insert_ranges.deinit(self.allocator);
        for (&self.macros) |*macro| {
            if (macro.*) |*list| {
                clearMacroSteps(self.allocator, list);
                list.deinit(self.allocator);
                macro.* = null;
            }
        }
        if (self.owns_registers) {
            self.registers.deinit();
            self.allocator.destroy(self.registers);
        }
        self.allocator.destroy(self);
    }

    pub fn setHistoryService(self: *HelixEngine, history: modal_host.IHistoryService) void {
        self.history = history;
    }

    pub fn setClipboardService(self: *HelixEngine, service: ?clipboard.IClipboardService) void {
        self.clipboard = service;
    }

    /// Helix-visible selections. While an insert session is active the editor
    /// only holds the insertion points; the recorded Helix ranges are the
    /// mapped insert ranges.
    pub fn activeSelections(self: *HelixEngine, allocator: Allocator) ![]Selection {
        if (self.mode == .insert and self.insert_ranges.items.len > 0) {
            const result = try allocator.alloc(Selection, self.insert_ranges.items.len);
            for (self.insert_ranges.items, 0..) |range, index| {
                result[index] = self.selectionFromRange(range);
            }
            return result;
        }
        const result = try allocator.alloc(Selection, self.selections.items.len);
        @memcpy(result, self.selections.items);
        return result;
    }

    /// Primary Helix-visible selection (index 0, matching the editor's primary
    /// cursor ordering).
    pub fn activePrimarySelection(self: *HelixEngine) Selection {
        if (self.mode == .insert and self.insert_ranges.items.len > 0) {
            return self.selectionFromRange(self.insert_ranges.items[0]);
        }
        if (self.selections.items.len > 0) return self.selections.items[0];
        return Selection.init(1, 1, 1, 1);
    }

    pub fn statusText(self: *HelixEngine) []const u8 {
        if (self.shell_prompt) |command| return switch (command) {
            .shell_pipe => "pipe:",
            .shell_pipe_to => "pipe-to:",
            .shell_keep_pipe => "keep-pipe:",
            .shell_insert_output => "insert-output:",
            .shell_append_output => "append-output:",
            else => unreachable,
        };
        return switch (self.mode) {
            .insert => "INS",
            .select => "SEL",
            .command_line => if (self.prompt_select) "SEL :" else "NOR :",
            .search_forward, .search_backward => if (self.prompt_select) "SEL search:" else "NOR search:",
            .select_regex => if (self.prompt_select) "SEL select:" else "NOR select:",
            .split_regex => if (self.prompt_select) "SEL split:" else "NOR split:",
            .keep_selections => if (self.prompt_select) "SEL keep:" else "NOR keep:",
            .remove_selections => if (self.prompt_select) "SEL remove:" else "NOR remove:",
            else => if (self.minor_select) "SEL" else "NOR",
        };
    }

    pub fn pendingStatus(self: *HelixEngine) []const u8 {
        if (self.hasPrompt()) return "";
        if (self.structure_message) |message| return message;
        var out = std.Io.Writer.fixed(&self.pending_buf);
        if (self.count_active) out.print("{d}", .{self.count}) catch return "";
        switch (self.register_copy) {
            .idle => {},
            .source => out.writeAll("Copy from register") catch return "",
            .destination => out.writeAll("Copy into register") catch return "",
        }
        if (self.waiting_register) out.writeByte('"') catch return "";
        if (self.selected_register) |name| out.print("\"{c}", .{name}) catch return "";
        if (self.pending_insert_register) out.writeAll("<C-r>") catch return "";
        if (self.pending_replace) out.writeByte('r') catch return "";
        out.writeAll(switch (self.mode) {
            .goto_mode => "g",
            .match_mode => if (self.pending_text_object) |around| (if (around) "ma" else "mi") else "m",
            .view_mode => if (self.sticky_view) "Z" else "z",
            .window_mode => "<C-w>",
            .space_mode => "<Space>",
            .left_bracket_mode => "[",
            .right_bracket_mode => "]",
            .surround_add => "ms",
            .surround_delete => "md",
            .surround_replace => "mr",
            else => "",
        }) catch return "";
        if (self.pending_find) |find| {
            const ch: u8 = if (find.till) (if (find.forward) 't' else 'T') else (if (find.forward) 'f' else 'F');
            out.writeByte(ch) catch return "";
        }
        return out.buffered();
    }

    pub fn resetInteractionState(self: *HelixEngine) void {
        self.cancelStructure();
        self.clearExpansions();
        if (self.hasPrompt()) self.cancelPrompt() catch {};
        self.resetPending();
        if (self.mode == .insert) {
            self.finishInsert() catch {};
        } else {
            self.stopInsertTracking();
        }
        self.surround = null;
        self.minor_select = false;
        if (self.mode != .insert) self.mode = .normal;
        self.syncStoreFromEditorIfNeeded() catch {};
    }

    /// Minor keymaps and prompts retain the mode from which they opened.
    pub fn keymapMode(self: *const HelixEngine) []const u8 {
        if (self.mode == .insert) return "insert";
        return if (self.extendMode() or (self.hasPrompt() and self.prompt_select)) "select" else "normal";
    }

    pub fn executeCommand(self: *HelixEngine, command: Command) !void {
        try self.syncStoreFromEditorIfNeeded();
        if (self.macro_recording) |index| {
            if (!self.replaying and command != .record_macro) {
                try self.macros[index].?.append(self.allocator, .{ .command = command });
            }
        }
        errdefer self.editor_closed = false;
        try self.dispatchNamedCommand(command);
        try self.finishCommand(false);
    }

    fn dispatchNamedCommand(self: *HelixEngine, command: Command) !void {
        self.cancelStructure();
        if (self.mode == .insert) {
            // Named insert edits need the same range tracking and undo
            // group as physical keys. Editor motions keep point selections.
            const input: ?InsertInput = switch (command) {
                .move_char_left => .{ .key = .{ .key = .left } },
                .move_char_right => .{ .key = .{ .key = .right } },
                .move_visual_line_up => .{ .key = .{ .key = .up } },
                .move_visual_line_down => .{ .key = .{ .key = .down } },
                .page_up => .{ .key = .{ .key = .page_up } },
                .page_down => .{ .key = .{ .key = .page_down } },
                .goto_line_start => .{ .key = .{ .key = .home } },
                .goto_line_end_newline => .{ .key = .{ .key = .end } },
                .insert_tab,
                .no_op,
                .commit_undo_checkpoint,
                .goto_next_tabstop,
                .goto_prev_tabstop,
                .completion,
                .signature_help,
                .hover,
                .smart_tab,
                .insert_newline,
                .insert_register,
                .delete_char_backward,
                .delete_char_forward,
                .delete_word_backward,
                .delete_word_forward,
                .kill_to_line_start,
                .kill_to_line_end,
                => .{ .command = command },
                else => null,
            };
            if (input) |insert| {
                _ = try self.handleInsert(insert);
                return;
            }
            if (command != .normal_mode and command != .exit_select_mode) try self.finishInsert();
        }
        switch (command) {
            .extend_line_up, .extend_line_down, .extend_visual_line_up, .extend_visual_line_down, .move_visual_line_up, .move_visual_line_down, .move_line_up, .move_line_down => {},
            else => self.desired_column = null,
        }
        try self.dispatchCommand(command);
    }

    pub fn handleKey(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        // Pointer selections, undo and editor commands can move the editor
        // cursor without a Helix key. Adopt them before the command runs.
        try self.syncStoreFromEditorIfNeeded();
        if (!self.replaying) {
            if (self.macro_recording != null and !isMacroStopKey(event)) {
                try self.recordMacroKey(event);
            }
        }
        errdefer self.editor_closed = false;
        const count_was_active = self.count_active;
        const consumed = try self.dispatchKey(event);
        try self.finishCommand(isCountDigitEvent(event, count_was_active));
        return consumed;
    }

    fn finishCommand(self: *HelixEngine, count_digit: bool) !void {
        // Helix clears the count after a completed keymap event unless the
        // key opened a prefix/prompt or was itself a count digit. Commands
        // that do not consume a count (paste, replace, insert-entry, ...)
        // must not leak it into the next command.
        if (!self.isCommandPrefix() and !count_digit) {
            self.count = 0;
            self.count_active = false;
        }
        if (self.editor_closed) {
            self.editor_closed = false;
            return;
        }
        // Commands that finish with an editor cursor (deletions, undo,
        // indentation) leave the projection one step behind; reconcile before
        // the next key.
        try self.syncStoreFromEditorIfNeeded();
        self.editor.ensureCursorVisible();
        self.ensureCursorInView();
        // The reference commits pending changes to history after each
        // non-insert key event; this is what makes `d u` undo the seeded edit
        // together with the delete while `x d u` undoes only the delete.
        if (self.mode != .insert) self.editor.commitUndoGroup();
    }

    fn dispatchKey(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        self.cancelStructure();
        return switch (self.mode) {
            .insert => self.handleInsert(.{ .key = event.* }),
            .command_line, .search_forward, .search_backward, .select_regex, .split_regex, .keep_selections, .remove_selections => self.handlePrompt(event),
            .surround_add, .surround_delete, .surround_replace => self.handleSurroundInput(event),
            else => self.handleNormalKey(event),
        };
    }

    // ------------------------------------------------------------------
    // Selections and positions
    // ------------------------------------------------------------------

    /// Helix's raw selections, independent of the editor's rendered caret.
    /// Insert mode is the exception: the editor's point selections are the
    /// insertion cursors and the Helix ranges live in `insert_ranges`.
    fn getSelections(self: *HelixEngine) ![]Selection {
        if (self.mode == .insert) return self.editor.getSelections(self.allocator);
        return self.allocator.dupe(Selection, self.selections.items);
    }

    /// Replaces Helix's raw selections and projects them to the editor.
    pub fn setSelections(self: *HelixEngine, selections: []const Selection) !void {
        if (selections.len == 0) return;
        self.clearExpansions();
        try self.writeSelections(selections);
    }

    fn writeSelections(self: *HelixEngine, selections: []const Selection) !void {
        if (self.mode == .insert) {
            try self.editor.setSelections(selections);
            return;
        }
        self.selections.clearRetainingCapacity();
        try self.selections.appendSlice(self.allocator, selections);
        try self.projectSelections();
    }

    /// Records a selection set the editor already holds, without emitting
    /// another cursor update. Used after an edit whose cursor computation the
    /// editor applied itself.
    fn adoptSelections(self: *HelixEngine, selections: []const Selection) !void {
        self.selections.clearRetainingCapacity();
        try self.selections.appendSlice(self.allocator, selections);
        self.projected.clearRetainingCapacity();
        try self.projected.appendSlice(self.allocator, selections);
    }

    /// Paints Helix's selection set through the editor: the caret is the block
    /// cursor and a forward selection stops before that cell. This is the
    /// deliberate projection that lets the shared editor view render Helix's
    /// selection-first model without a modal editor mode.
    fn projectSelections(self: *HelixEngine) !void {
        try self.refreshProjectedSelections();
        try self.editor.setSelections(self.projected.items);
    }

    /// Rebuilds the editor-facing projection from the canonical selection set
    /// without assigning it. Callers that leave the editor's own cursor state
    /// in place use this so the cursor's `leftoverVisibleColumns` survives.
    fn refreshProjectedSelections(self: *HelixEngine) !void {
        self.projected.clearRetainingCapacity();
        try self.projected.ensureTotalCapacity(self.allocator, self.selections.items.len);
        for (self.selections.items) |selection| {
            self.projected.appendAssumeCapacity(self.displaySelection(selection));
        }
    }

    /// Records a selection set without emitting another cursor update and
    /// recomputes its block-cursor projection.
    fn storeSelections(self: *HelixEngine, selections: []const Selection) !void {
        self.selections.clearRetainingCapacity();
        try self.selections.appendSlice(self.allocator, selections);
        try self.refreshProjectedSelections();
    }

    /// Adopts the selections the editor moved itself during a wrapped-line
    /// motion. The editor's `leftoverVisibleColumns` is the desired column that
    /// the next `j`/`k` reuses; re-projecting through `setSelections` would
    /// rebuild the cursor state with a zero leftover and lose that column.
    fn adoptMovedSelections(self: *HelixEngine, selections: []const Selection) !void {
        const raw = try self.allocator.alloc(Selection, selections.len);
        defer self.allocator.free(raw);
        for (selections, 0..) |selection, index| {
            raw[index] = rawSelectionFromDisplay(self.editor.model, selection);
        }
        const normalized = try self.normalizeInPlace(raw);
        if (normalized.len == 0) {
            try self.storeSelections(&.{Selection.init(1, 1, 1, 1)});
        } else {
            try self.storeSelections(normalized);
        }
    }

    fn displaySelection(self: *HelixEngine, selection: Selection) Selection {
        const anchor = selection.getSelectionStart();
        const head = selection.getPosition();
        if (Position.compare(anchor, head) >= 0) return selection;
        const cursor_position = helixSelection.prevGraphemePosition(self.editor.model, head) catch head;
        return Selection.init(anchor.lineNumber, anchor.column, cursor_position.lineNumber, cursor_position.column);
    }

    /// Recovers a raw Helix range from the editor's display projection after
    /// an external cursor change (pointer, undo, editor command). An empty
    /// selection is left as a point: it is the editor's normal caret encoding
    /// and commands widen it where Helix needs a one-grapheme range.
    pub fn rawSelectionFromDisplay(model: *TextModel, selection: Selection) Selection {
        const anchor = selection.getSelectionStart();
        const head = selection.getPosition();
        if (Position.compare(anchor, head) >= 0) return selection;
        const raw_head = helixSelection.nextGraphemePosition(model, head) catch head;
        return Selection.init(anchor.lineNumber, anchor.column, raw_head.lineNumber, raw_head.column);
    }

    fn selectionsEqual(a: []const Selection, b: []const Selection) bool {
        if (a.len != b.len) return false;
        for (a, b) |*left, *right| {
            if (!Selection.equalsSelection(left, right)) return false;
        }
        return true;
    }

    /// Reconciles Helix's store with the editor when an external action
    /// changed the cursor state. Projected selections are the common case and
    /// leave the store untouched.
    fn syncStoreFromEditorIfNeeded(self: *HelixEngine) !void {
        if (self.mode == .insert) return;
        const current = try self.editor.getSelections(self.allocator);
        defer self.allocator.free(current);
        if (selectionsEqual(current, self.projected.items)) return;
        self.clearExpansions();
        const raw = try self.allocator.alloc(Selection, current.len);
        defer self.allocator.free(raw);
        for (current, 0..) |selection, index| raw[index] = rawSelectionFromDisplay(self.editor.model, selection);
        // External actions have already applied their display selection. Adopt
        // it without writing the selection back or revealing the old caret;
        // pointer reset runs before the editor classifies the new click.
        try self.selections.ensureTotalCapacity(self.allocator, raw.len);
        try self.projected.ensureTotalCapacity(self.allocator, current.len);
        self.selections.clearRetainingCapacity();
        self.selections.appendSliceAssumeCapacity(raw);
        self.projected.clearRetainingCapacity();
        self.projected.appendSliceAssumeCapacity(current);
    }

    fn editorSelections(self: *HelixEngine) ![]Selection {
        return self.editor.getSelections(self.allocator);
    }

    fn rememberSelections(self: *HelixEngine, selections: []const Selection) !void {
        self.last_selections.clearRetainingCapacity();
        try self.last_selections.appendSlice(self.allocator, selections);
    }

    /// Native byte length of the model text used by the Helix offset helpers.
    /// Ranges/offsets come from `TextModel.getOffsetAt`/`getPositionAt`, so the
    /// text must keep its real line endings (CRLF is two bytes). The snapshot
    /// is only read by offset-based commands; it is not retained.
    fn modelLength(self: *HelixEngine) usize {
        return self.editor.model.getValueLength(null, false);
    }

    fn selectionRange(self: *HelixEngine, selection: Selection) helixSelection.Range {
        return .{
            .anchor = self.editor.model.getOffsetAt(selection.getSelectionStart()),
            .head = self.editor.model.getOffsetAt(selection.getPosition()),
        };
    }

    fn selectionFromRange(self: *HelixEngine, range: helixSelection.Range) Selection {
        const length = self.modelLength();
        const anchor = self.editor.model.getPositionAt(@min(range.anchor, length));
        const head = self.editor.model.getPositionAt(@min(range.head, length));
        return Selection.init(anchor.lineNumber, anchor.column, head.lineNumber, head.column);
    }

    fn ensureSelection(self: *HelixEngine, text: []const u8, selection: Selection) Selection {
        return self.selectionFromRange(helixSelection.ensureInvariants(text, self.selectionRange(selection)));
    }

    /// Helix `Range::cursor()`: the block-cursor position of a selection.
    fn selectionCursor(self: *HelixEngine, selection: Selection) Position {
        return helixSelection.cursorPosition(self.editor.model, selection) catch selection.getPosition();
    }

    fn clampPosition(self: *HelixEngine, position: Position) Position {
        const line_count = self.editor.model.getLineCount();
        const line = @min(@max(position.lineNumber, 1), line_count);
        const max_column = self.editor.model.getLineMaxColumn(line);
        return Position.init(line, @min(@max(position.column, 1), max_column));
    }

    fn lineMaxColumn(self: *HelixEngine, line: usize) usize {
        const line_count = self.editor.model.getLineCount();
        return self.editor.model.getLineMaxColumn(@min(@max(line, 1), line_count));
    }

    fn firstNonBlank(self: *HelixEngine, line: usize) Position {
        const column = self.editor.model.getLineFirstNonWhitespaceColumn(line) catch 1;
        return Position.init(line, column);
    }

    fn lineEndPosition(self: *HelixEngine, line: usize) Position {
        return Position.init(line, self.lineMaxColumn(line));
    }

    fn lastCharPosition(self: *HelixEngine, line: usize) Position {
        const content = self.editor.model.getLineContent(line) catch return Position.init(line, 1);
        var mutable = content;
        defer mutable.deinit();
        if (mutable.items.len == 0) return Position.init(line, 1);
        var last: usize = 1;
        var index: usize = 0;
        while (index < mutable.items.len) {
            last = index + 1;
            index += std.unicode.utf8ByteSequenceLength(mutable.items[index]) catch 1;
        }
        return Position.init(line, last);
    }

    fn nextColumn(self: *HelixEngine, line: usize, column: usize) !usize {
        const content = try self.editor.model.getLineContent(line);
        defer content.deinit();
        if (column > content.items.len) return column;
        const len = std.unicode.utf8ByteSequenceLength(content.items[column - 1]) catch 1;
        return @min(column + len, content.items.len + 1);
    }

    fn prevColumn(self: *HelixEngine, line: usize, column: usize) !usize {
        if (column <= 1) return 1;
        const content = try self.editor.model.getLineContent(line);
        defer content.deinit();
        var last: usize = 1;
        var index: usize = 0;
        while (index < content.items.len and index + 1 < column) {
            last = index + 1;
            index += std.unicode.utf8ByteSequenceLength(content.items[index]) catch 1;
        }
        return last;
    }

    fn rightPosition(self: *HelixEngine, position: Position, count: usize) !Position {
        var line = position.lineNumber;
        var column = position.column;
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            const max_column = self.lineMaxColumn(line);
            if (column < max_column) {
                column = try self.nextColumn(line, column);
            } else if (line < self.editor.model.getLineCount()) {
                line += 1;
                column = 1;
            } else break;
        }
        return Position.init(line, column);
    }

    fn leftPosition(self: *HelixEngine, position: Position, count: usize) !Position {
        var line = position.lineNumber;
        var column = position.column;
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            if (column > 1) {
                column = try self.prevColumn(line, column);
            } else if (line > 1) {
                line -= 1;
                column = try self.prevColumn(line, self.lineMaxColumn(line) + 1);
            } else break;
        }
        return Position.init(line, column);
    }

    fn positionAfter(self: *HelixEngine, position: Position) !Position {
        return self.rightPosition(position, 1);
    }

    fn charRangeAt(self: *HelixEngine, position: Position) !Range {
        const clamped = self.clampPosition(position);
        const content = try self.editor.model.getLineContent(clamped.lineNumber);
        defer content.deinit();
        if (clamped.column <= content.items.len) {
            const len = std.unicode.utf8ByteSequenceLength(content.items[clamped.column - 1]) catch 1;
            return Range.init(clamped.lineNumber, clamped.column, clamped.lineNumber, @min(clamped.column + len, content.items.len + 1));
        }
        if (clamped.lineNumber < self.editor.model.getLineCount()) {
            return Range.init(clamped.lineNumber, self.lineMaxColumn(clamped.lineNumber), clamped.lineNumber + 1, 1);
        }
        return Range.init(clamped.lineNumber, self.lineMaxColumn(clamped.lineNumber), clamped.lineNumber, self.lineMaxColumn(clamped.lineNumber));
    }

    fn effectiveRange(self: *HelixEngine, selection: Selection) !Range {
        if (!selection.isEmpty()) {
            return Range.init(
                selection.startLineNumber,
                selection.startColumn,
                selection.endLineNumber,
                selection.endColumn,
            );
        }
        return self.charRangeAt(selection.getPosition());
    }

    fn isLinewiseSelection(self: *HelixEngine, selection: Selection) bool {
        if (selection.isEmpty() or selection.startColumn != 1) return false;
        // Helix requires the selected slice to span at least two lines before
        // it is linewise; a one-line range is never linewise.
        if (selection.endLineNumber <= selection.startLineNumber) return false;
        if (selection.endColumn == 1) return true;
        return selection.endLineNumber == self.editor.model.getLineCount() and
            selection.endColumn == self.lineMaxColumn(selection.endLineNumber);
    }

    fn linewiseRange(self: *HelixEngine, line: usize, count: usize) !Range {
        const line_count = self.editor.model.getLineCount();
        const start = @min(@max(line, 1), line_count);
        const boundary = start + @max(count, 1);
        if (boundary <= line_count) {
            return Range.init(start, 1, boundary, 1);
        }
        if (start > 1) {
            return Range.init(start - 1, self.lineMaxColumn(start - 1), line_count, self.lineMaxColumn(line_count));
        }
        return Range.init(1, 1, line_count, self.lineMaxColumn(line_count));
    }

    fn lineBoundsRange(self: *HelixEngine, selection: Selection, include_break: bool) !Range {
        const lines = helixSelection.lineRange(selection);
        const start_line = lines.first;
        const end_line = lines.last;
        if (include_break and end_line < self.editor.model.getLineCount()) {
            return Range.init(start_line, 1, end_line + 1, 1);
        }
        return Range.init(start_line, 1, end_line, self.lineMaxColumn(end_line));
    }

    fn normalizeSelections(self: *HelixEngine, selections: []const Selection) ![]Selection {
        const copy = try self.allocator.alloc(Selection, @max(selections.len, 1));
        errdefer self.allocator.free(copy);
        @memcpy(copy[0..selections.len], selections);
        const normalized = try self.normalizeInPlace(copy[0..selections.len]);
        if (normalized.len == 0) {
            copy[0] = Selection.init(1, 1, 1, 1);
            return self.allocator.realloc(copy, 1);
        }
        return self.allocator.realloc(copy, normalized.len);
    }

    fn normalizeInPlace(self: *HelixEngine, selections: []Selection) ![]Selection {
        return self.normalizeInPlaceWithPrimary(selections, null);
    }

    fn normalizeInPlaceWithPrimary(self: *HelixEngine, selections: []Selection, wanted_primary: ?Selection) ![]Selection {
        if (selections.len == 0) return selections[0..0];
        const model = self.editor.model;
        for (selections) |*selection| {
            selection.* = try helixSelection.ensureSelectionInvariants(model, selection.*);
        }
        // The engine stores Helix's primary selection first, so its range is
        // tracked across the sort/merge and moved back to index 0 below.
        // `Selection::normalize` keeps `primary_index` pointing at the same
        // range for the same reason.
        var primary_selection = if (wanted_primary) |wanted|
            try helixSelection.ensureSelectionInvariants(model, wanted)
        else
            selections[0];

        const Context = struct {
            fn lessThan(_: void, a: Selection, b: Selection) bool {
                const start_cmp = Position.compare(a.getStartPosition(), b.getStartPosition());
                if (start_cmp != 0) return start_cmp < 0;
                const end_cmp = Position.compare(a.getEndPosition(), b.getEndPosition());
                if (end_cmp != 0) return end_cmp < 0;
                return Position.compare(a.getSelectionStart(), b.getSelectionStart()) < 0;
            }
        };
        std.mem.sortUnstable(Selection, selections, {}, Context.lessThan);

        var len: usize = 0;
        for (selections) |entry| {
            if (len > 0) {
                const previous = &selections[len - 1];
                if (helixSelection.selectionOverlaps(previous.*, entry)) {
                    const merged = helixSelection.selectionMerge(previous.*, entry);
                    if (Selection.equalsSelection(previous, &primary_selection) or
                        Selection.equalsSelection(&entry, &primary_selection))
                    {
                        primary_selection = merged;
                    }
                    previous.* = merged;
                    continue;
                }
            }
            selections[len] = entry;
            len += 1;
        }
        for (selections[0..len], 0..) |entry, index| {
            if (!Selection.equalsSelection(&entry, &primary_selection)) continue;
            if (index != 0) {
                std.mem.copyBackwards(Selection, selections[1 .. index + 1], selections[0..index]);
                selections[0] = entry;
            }
            break;
        }
        return selections[0..len];
    }

    fn setNormalizedSelections(self: *HelixEngine, selections: []const Selection) !void {
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.setSelections(normalized);
    }

    fn setMovedSelections(self: *HelixEngine, selections: []Selection) !void {
        const normalized = try self.normalizeInPlace(selections);
        if (normalized.len == 0) {
            try self.setSelections(&.{Selection.init(1, 1, 1, 1)});
        } else {
            try self.setSelections(normalized);
        }
    }

    fn rangeText(self: *HelixEngine, range: Range) ![]u8 {
        var value = try self.editor.model.getValueInRange(range, .LF);
        defer value.deinit();
        return self.allocator.dupe(u8, value.items);
    }

    fn modelValue(self: *HelixEngine) !String {
        // Keep the model's native line endings: Helix ranges are offsets into
        // the real document text, and CRLF is one grapheme cluster.
        return self.editor.model.getValue(null, false);
    }

    // ------------------------------------------------------------------
    // Word and character motions
    // ------------------------------------------------------------------

    fn wordClassAt(text: []const u8, offset: usize) u8 {
        if (offset >= text.len) return 0;
        const byte = text[offset];
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') return 0;
        if (byte < 128) {
            if (std.ascii.isAlphanumeric(byte) or byte == '_') return 1;
            return 2;
        }
        return 1;
    }

    fn nextCodepointOffset(text: []const u8, offset: usize) usize {
        if (offset >= text.len) return text.len;
        const len = std.unicode.utf8ByteSequenceLength(text[offset]) catch 1;
        return @min(offset + len, text.len);
    }

    fn prevCodepointOffset(text: []const u8, offset: usize) usize {
        if (offset == 0) return 0;
        var index = offset - 1;
        while (index > 0 and (text[index] & 0xC0) == 0x80) index -= 1;
        return index;
    }

    const CharCategory = enum { eol, whitespace, word, punctuation, unknown };

    fn isLineEndingCp(ch: u21) bool {
        return ch == '\n' or ch == '\r';
    }

    fn isWhitespaceCp(ch: u21) bool {
        return switch (ch) {
            ' ', '\t', 0x0B, 0x0C, 0x00A0, 0x1680 => true,
            else => false,
        };
    }

    fn isWordCp(ch: u21) bool {
        if (ch < 128) return std.ascii.isAlphanumeric(@intCast(ch)) or ch == '_';
        return true;
    }

    fn categoryOf(ch: u21) CharCategory {
        if (isLineEndingCp(ch)) return .eol;
        if (isWhitespaceCp(ch)) return .whitespace;
        if (isWordCp(ch)) return .word;
        if (ch < 128) return .punctuation;
        return .unknown;
    }

    fn codepointAt(text: []const u8, offset: usize) ?u21 {
        if (offset >= text.len) return null;
        const len = std.unicode.utf8ByteSequenceLength(text[offset]) catch 1;
        if (offset + len > text.len) return null;
        return std.unicode.utf8Decode(text[offset .. offset + len]) catch null;
    }

    fn nextCharOffset(text: []const u8, offset: usize) usize {
        if (offset >= text.len) return text.len;
        return @min(offset + (std.unicode.utf8ByteSequenceLength(text[offset]) catch 1), text.len);
    }

    fn isWordBoundaryCp(a: u21, b: u21) bool {
        return categoryOf(a) != categoryOf(b);
    }

    fn isLongWordBoundaryCp(a: u21, b: u21) bool {
        const a_cat = categoryOf(a);
        const b_cat = categoryOf(b);
        // Helix movement::is_long_word_boundary treats word and punctuation
        // as a single category in both directions.
        if ((a_cat == .word and b_cat == .punctuation) or
            (a_cat == .punctuation and b_cat == .word)) return false;
        return a_cat != b_cat;
    }

    const WordKind = enum { regular, long, sub };

    fn reachedWordTarget(target: WordMotion, kind: WordKind, prev_ch: u21, next_ch: u21) bool {
        const boundary = switch (kind) {
            .regular => isWordBoundaryCp(prev_ch, next_ch),
            .long => isLongWordBoundaryCp(prev_ch, next_ch),
            .sub => blk: {
                if (isWordBoundaryCp(prev_ch, next_ch)) break :blk true;
                if (categoryOf(prev_ch) != .word) break :blk false;
                if ((prev_ch == '_') != (next_ch == '_')) break :blk true;
                const backward = target == .prev_start or target == .prev_end;
                const left = if (backward) next_ch else prev_ch;
                const right = if (backward) prev_ch else next_ch;
                const has_type = onig.OnigEncodingUTF8.is_code_ctype.?;
                break :blk has_type(left, onig.ONIGENC_CTYPE_LOWER) != 0 and has_type(right, onig.ONIGENC_CTYPE_UPPER) != 0;
            },
        };
        if (!boundary) return false;
        const ch = switch (target) {
            .next_start, .prev_end => next_ch,
            .next_end, .prev_start => prev_ch,
        };
        return isLineEndingCp(next_ch) or !(isWhitespaceCp(ch) or (kind == .sub and ch == '_'));
    }

    /// Command-local single-line cache for Position-native word motions.
    const LineCursor = struct {
        model: *TextModel,
        line_count: usize,
        cached_line: usize = 0,
        cached_content: String = String.Empty,

        fn init(model: *TextModel) LineCursor {
            return .{ .model = model, .line_count = model.getLineCount() };
        }

        fn deinit(self: *LineCursor) void {
            self.cached_content.deinit();
        }

        fn lineBytes(self: *LineCursor, line: usize) ![]const u8 {
            if (self.cached_line != line) {
                const content = try self.model.getLineContent(line);
                self.cached_content.deinit();
                self.cached_content = content;
                self.cached_line = line;
            }
            return self.cached_content.items;
        }

        fn isEof(self: *LineCursor, pos: Position) !bool {
            if (pos.lineNumber < self.line_count) return false;
            const bytes = try self.lineBytes(self.line_count);
            return pos.column - 1 >= bytes.len;
        }

        fn codepointAtPos(self: *LineCursor, pos: Position) !?u21 {
            const bytes = try self.lineBytes(pos.lineNumber);
            const idx = pos.column - 1;
            if (idx < bytes.len) return codepointAt(bytes, idx);
            if (pos.lineNumber < self.line_count) return '\n';
            return null;
        }

        fn nextCodepointPos(self: *LineCursor, pos: Position) !Position {
            const bytes = try self.lineBytes(pos.lineNumber);
            const idx = pos.column - 1;
            if (idx < bytes.len) {
                const step = std.unicode.utf8ByteSequenceLength(bytes[idx]) catch 1;
                return Position.init(pos.lineNumber, @min(idx + step, bytes.len) + 1);
            }
            if (pos.lineNumber < self.line_count) {
                return Position.init(pos.lineNumber + 1, 1);
            }
            return Position.init(pos.lineNumber, bytes.len + 1);
        }

        fn prevCodepointPos(self: *LineCursor, pos: Position) !Position {
            if (pos.column > 1) {
                const bytes = try self.lineBytes(pos.lineNumber);
                var idx = @min(pos.column - 1, bytes.len);
                if (idx > 0) {
                    idx -= 1;
                    while (idx > 0 and (bytes[idx] & 0xC0) == 0x80) idx -= 1;
                    return Position.init(pos.lineNumber, idx + 1);
                }
            }
            if (pos.lineNumber <= 1) return Position.init(1, 1);
            const prev_line = pos.lineNumber - 1;
            const bytes = try self.lineBytes(prev_line);
            return Position.init(prev_line, bytes.len + 1);
        }
    };

    /// Helix `movement::word_move` / `range_to_target` in Position coordinates.
    fn wordMovePosition(cursor: *LineCursor, selection: Selection, count: usize, target: WordMotion, kind: WordKind) !Selection {
        const is_prev = target == .prev_start or target == .prev_end;
        const anchor_in = selection.getSelectionStart();
        const head_in = selection.getPosition();
        if (is_prev and head_in.lineNumber == 1 and head_in.column == 1) return selection;
        if (!is_prev and try cursor.isEof(head_in)) return selection;

        const forward = Position.compare(anchor_in, head_in) < 0;
        var current = if (is_prev)
            (if (forward) blk: {
                const prev = try helixSelection.prevGraphemePosition(cursor.model, head_in);
                break :blk Selection.init(head_in.lineNumber, head_in.column, prev.lineNumber, prev.column);
            } else blk: {
                const next = try helixSelection.nextGraphemePosition(cursor.model, head_in);
                break :blk Selection.init(next.lineNumber, next.column, head_in.lineNumber, head_in.column);
            })
        else
            (if (forward) blk: {
                const prev = try helixSelection.prevGraphemePosition(cursor.model, head_in);
                break :blk Selection.init(prev.lineNumber, prev.column, head_in.lineNumber, head_in.column);
            } else blk: {
                const next = try helixSelection.nextGraphemePosition(cursor.model, head_in);
                break :blk Selection.init(head_in.lineNumber, head_in.column, next.lineNumber, next.column);
            });

        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            const next = try wordRangeToTargetPosition(cursor, current, target, kind);
            if (Selection.equalsSelection(&next, &current)) break;
            current = next;
        }
        return current;
    }

    fn wordRangeToTargetPosition(cursor: *LineCursor, origin: Selection, target: WordMotion, kind: WordKind) !Selection {
        const is_prev = target == .prev_start or target == .prev_end;
        var anchor = origin.getSelectionStart();
        var head = origin.getPosition();

        if (!is_prev) {
            var prev_ch: ?u21 = if (head.lineNumber > 1 or head.column > 1)
                try cursor.codepointAtPos(try cursor.prevCodepointPos(head))
            else
                null;
            while (!try cursor.isEof(head)) {
                const ch = try cursor.codepointAtPos(head) orelse break;
                if (!isLineEndingCp(ch)) break;
                prev_ch = ch;
                head = try cursor.nextCodepointPos(head);
            }
            if (prev_ch) |ch| {
                if (isLineEndingCp(ch)) anchor = head;
            }
            const head_start = head;
            while (!try cursor.isEof(head)) {
                const next_ch = try cursor.codepointAtPos(head) orelse break;
                const reached = if (prev_ch) |prev| reachedWordTarget(target, kind, prev, next_ch) else true;
                if (reached) {
                    if (head.equals(head_start)) {
                        anchor = head;
                    } else break;
                }
                prev_ch = next_ch;
                head = try cursor.nextCodepointPos(head);
            }
        } else {
            var prev_ch: ?u21 = if (!try cursor.isEof(head)) try cursor.codepointAtPos(head) else null;
            while (head.lineNumber > 1 or head.column > 1) {
                const start = try cursor.prevCodepointPos(head);
                const ch = try cursor.codepointAtPos(start) orelse break;
                if (!isLineEndingCp(ch)) break;
                prev_ch = ch;
                head = start;
            }
            if (prev_ch) |ch| {
                if (isLineEndingCp(ch)) anchor = head;
            }
            const head_start = head;
            while (head.lineNumber > 1 or head.column > 1) {
                const start = try cursor.prevCodepointPos(head);
                const next_ch = try cursor.codepointAtPos(start) orelse break;
                const reached = if (prev_ch) |prev| reachedWordTarget(target, kind, prev, next_ch) else true;
                if (reached) {
                    if (head.equals(head_start)) {
                        anchor = head;
                    } else break;
                }
                prev_ch = next_ch;
                head = start;
            }
        }
        return Selection.init(anchor.lineNumber, anchor.column, head.lineNumber, head.column);
    }

    fn findCharOffset(text: []const u8, start: usize, needle: []const u8, forward: bool) ?usize {
        if (needle.len == 0) return null;
        if (forward) {
            if (start >= text.len) return null;
            return std.mem.indexOfPos(u8, text, start, needle);
        }
        if (text.len < needle.len) return null;
        const end = @min(start, text.len - needle.len + 1);
        var index = end;
        while (index > 0) {
            index -= 1;
            if (std.mem.eql(u8, text[index .. index + needle.len], needle)) return index;
        }
        return null;
    }

    // ------------------------------------------------------------------
    // Batched edits
    // ------------------------------------------------------------------

    fn applyEditBatch(self: *HelixEngine, edits: []const PendingEdit, outcome: EditOutcome) !void {
        if (edits.len == 0) return;

        const order = try self.allocator.alloc(usize, edits.len);
        defer self.allocator.free(order);
        for (order, 0..) |*slot, index| slot.* = index;
        const SortContext = struct {
            edits: []const PendingEdit,

            fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                const start_cmp = Position.compare(ctx.edits[a].range.startPosition(), ctx.edits[b].range.startPosition());
                if (start_cmp != 0) return start_cmp < 0;
                return Position.compare(ctx.edits[a].range.endPosition(), ctx.edits[b].range.endPosition()) < 0;
            }
        };
        std.mem.sortUnstable(usize, order, SortContext{ .edits = edits }, SortContext.lessThan);

        const starts = try self.allocator.alloc(Position, edits.len);
        defer self.allocator.free(starts);
        const ends = try self.allocator.alloc(Position, edits.len);
        defer self.allocator.free(ends);

        // Compute post-edit positions in one O(N) pass over sorted edits
        // without copying the document or rescanning from byte 0.
        var line_delta: isize = 0;
        var last_orig_end_line: usize = 0;
        var col_delta: isize = 0;
        var prev_end: ?Position = null;
        for (order) |index| {
            const edit = edits[index];
            const orig_start = edit.range.startPosition();
            const orig_end = edit.range.endPosition();
            if (prev_end) |pe| {
                if (Position.compare(orig_start, pe) < 0) return error.OverlappingEdits;
            }
            prev_end = orig_end;

            const new_start_line: usize = @intCast(@as(isize, @intCast(orig_start.lineNumber)) + line_delta);
            const start_col_shift: isize = if (orig_start.lineNumber == last_orig_end_line) col_delta else 0;
            const new_start_col: usize = @intCast(@as(isize, @intCast(orig_start.column)) + start_col_shift);
            const eol = eol_counter.countEOL(edit.text);
            const new_end_line = new_start_line + eol.eolCount;
            const new_end_col = if (eol.eolCount == 0)
                new_start_col + eol.firstLineLength
            else
                eol.lastLineLength + 1;

            starts[index] = Position.init(new_start_line, new_start_col);
            ends[index] = Position.init(new_end_line, new_end_col);

            const deleted_lines: isize = @intCast(orig_end.lineNumber - orig_start.lineNumber);
            const added_lines: isize = @intCast(eol.eolCount);
            line_delta += added_lines - deleted_lines;
            last_orig_end_line = orig_end.lineNumber;
            col_delta = @as(isize, @intCast(new_end_col)) - @as(isize, @intCast(orig_end.column));
        }

        const translated = try self.allocator.alloc(modal_host.ITextEdit, edits.len);
        defer self.allocator.free(translated);
        for (edits, 0..) |edit, index| {
            translated[index] = .{ .range = edit.range, .text = edit.text };
        }

        const cursors = if (outcome == .cursor_end) ends else starts;
        try self.editor.applyEdits(translated, cursors);

        if (outcome == .inserted_range) {
            const selections = try self.allocator.alloc(Selection, edits.len);
            defer self.allocator.free(selections);
            for (selections, 0..) |*selection, index| {
                const anchor = if (edits[index].reverse_selection) ends[index] else starts[index];
                const head = if (edits[index].reverse_selection) starts[index] else ends[index];
                selection.* = Selection.init(anchor.lineNumber, anchor.column, head.lineNumber, head.column);
            }
            try self.setSelections(selections);
        } else {
            // The edit leaves the editor's caret at the deletion point; Helix
            // stores that point as the current range until the next command
            // widens it.
            const points = try self.allocator.alloc(Selection, cursors.len);
            defer self.allocator.free(points);
            for (cursors, 0..) |point, index| {
                points[index] = Selection.init(point.lineNumber, point.column, point.lineNumber, point.column);
            }
            try self.adoptSelections(points);
        }
    }

    fn beginUndoGroup(self: *HelixEngine) void {
        self.editor.beginUndoGroup();
    }

    fn endUndoGroup(self: *HelixEngine) void {
        self.editor.endUndoGroup();
    }

    // ------------------------------------------------------------------
    // Normal-mode dispatch
    // ------------------------------------------------------------------

    fn handleNormalKey(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        self.cancelStructure();
        if (self.register_copy != .idle) {
            const name: ?u8 = switch (event.key) {
                .char => |ch| std.math.cast(u8, ch),
                .text => |text| if (text.len == 1) text[0] else null,
                else => null,
            };
            if (name) |key| try self.copyRegister(key) else self.cancelRegisterCopy();
            return true;
        }
        if (self.waiting_register) {
            self.waiting_register = false;
            switch (event.key) {
                .char => |char| {
                    self.selected_register = if (char <= 0xFF) @intCast(char) else 0;
                    return true;
                },
                .text => |text| {
                    if (text.len > 0) self.selected_register = text[0];
                    return true;
                },
                .escape => return true,
                else => return true,
            }
        }
        if (self.pending_find) |find| {
            self.pending_find = null;
            switch (event.key) {
                .char => |char| {
                    try self.findChar(char, find.forward, find.till, self.takeCount(), find.extend);
                    return true;
                },
                .text => |text| {
                    if (text.len > 0) {
                        var view = std.unicode.Utf8View.init(text) catch return true;
                        var iterator = view.iterator();
                        if (iterator.nextCodepoint()) |char| {
                            try self.findChar(char, find.forward, find.till, self.takeCount(), find.extend);
                        }
                    }
                    return true;
                },
                else => return true,
            }
        }
        if (self.pending_replace) {
            self.pending_replace = false;
            switch (event.key) {
                .char => |char| {
                    try self.replaceChars(char);
                    return true;
                },
                .text => |text| {
                    var view = std.unicode.Utf8View.init(text) catch return true;
                    var iterator = view.iterator();
                    if (iterator.nextCodepoint()) |char| try self.replaceChars(char);
                    return true;
                },
                .enter => {
                    try self.replaceChars('\n');
                    return true;
                },
                .tab => {
                    try self.replaceChars('\t');
                    return true;
                },
                .escape => {
                    self.mode = if (self.minor_select) .select else .normal;
                    return true;
                },
                else => return true,
            }
        }
        if (self.pending_insert_register) {
            self.pending_insert_register = false;
            switch (event.key) {
                .char => |char| {
                    if (char <= 0xFF) try self.insertRegisterAt(@intCast(char));
                    return true;
                },
                .text => |text| {
                    if (text.len > 0) try self.insertRegisterAt(text[0]);
                    return true;
                },
                else => return true,
            }
        }

        switch (self.mode) {
            .goto_mode => return self.handleGotoKey(event),
            .match_mode => return self.handleMatchKey(event),
            .view_mode => return self.handleViewKey(event),
            .window_mode => return self.handleWindowKey(event),
            .space_mode => return self.handleSpaceKey(event),
            .left_bracket_mode => return self.handleBracketKey(event, false),
            .right_bracket_mode => return self.handleBracketKey(event, true),
            .surround_add, .surround_delete, .surround_replace => return self.handleSurroundInput(event),
            else => {},
        }

        switch (event.key) {
            .char => |char| {
                if (event.mods.ctrl) return self.handleCtrl(char);
                if (event.mods.alt) return self.handleAlt(if (event.mods.shift and char == 'i') 'I' else char);
                return self.handleNormalChar(char);
            },
            .text => |text| {
                var view = std.unicode.Utf8View.init(text) catch return false;
                var iterator = view.iterator();
                var consumed = false;
                while (iterator.i < text.len) {
                    if (self.mode == .insert) {
                        var remaining = event.*;
                        remaining.key = .{ .text = text[iterator.i..] };
                        return (try self.handleInsert(.{ .key = remaining })) or consumed;
                    }
                    var single = KeyInputEvent{ .key = .{ .char = iterator.nextCodepoint().? }, .mods = event.mods };
                    consumed = (try self.handleNormalKey(&single)) or consumed;
                }
                return consumed;
            },
            .escape => {
                try self.dispatchCommand(if (self.mode == .select) .exit_select_mode else .normal_mode);
                return true;
            },
            .enter => {
                try self.lineDown(false, 1);
                return true;
            },
            .backspace => {
                self.desired_column = null;
                try self.moveChar(false, false, 1);
                return true;
            },
            .delete => {
                self.desired_column = null;
                try self.deleteSelections(true);
                return true;
            },
            .left => {
                if (event.mods.alt) {
                    try self.dispatchCommand(.select_prev_sibling);
                    return true;
                }
                self.desired_column = null;
                try self.moveChar(false, self.extendMode(), self.takeCount());
                return true;
            },
            .right => {
                if (event.mods.alt) {
                    try self.dispatchCommand(.select_next_sibling);
                    return true;
                }
                self.desired_column = null;
                try self.moveChar(true, self.extendMode(), self.takeCount());
                return true;
            },
            .up => {
                if (event.mods.alt) {
                    try self.dispatchCommand(.expand_selection);
                    return true;
                }
                try self.lineUp(self.extendMode(), self.takeCount());
                return true;
            },
            .down => {
                if (event.mods.alt) {
                    try self.dispatchCommand(if (event.mods.shift) .select_all_children else .shrink_selection);
                    return true;
                }
                try self.lineDown(self.extendMode(), self.takeCount());
                return true;
            },
            .home => {
                self.desired_column = null;
                try self.dispatchCommand(.goto_line_start);
                return true;
            },
            .end => {
                self.desired_column = null;
                try self.dispatchCommand(.goto_line_end);
                return true;
            },
            .page_up => {
                self.desired_column = null;
                try self.dispatchCommand(.page_up);
                return true;
            },
            .page_down => {
                self.desired_column = null;
                try self.dispatchCommand(.page_down);
                return true;
            },
            .tab => {
                self.desired_column = null;
                try self.dispatchCommand(.jump_forward);
                return true;
            },
            .insert, .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .backtab, .paste_start, .paste_end => return false,
        }
    }

    fn structureMessage(self: *HelixEngine, message: []const u8) void {
        self.structure_message = message;
        self.window.setMessage(message);
        // Asynchronous replies arrive after the regular key/status update.
        if (self.on_structure_message) |listener| listener.show(listener.context, message);
    }

    pub fn cancelStructure(self: *HelixEngine) void {
        self.structure_message = null;
        if (self.pending_structure) |request| {
            self.pending_structure = null;
            request.deinit();
        }
    }

    fn clearExpansions(self: *HelixEngine) void {
        while (self.expansions.pop()) |item| self.allocator.free(item);
    }

    fn structural(self: *HelixEngine, intent: structure.Intent) !void {
        self.cancelStructure();
        self.desired_column = null;
        const version = self.editor.model.getVersionId();
        if (self.expansion_version != version or (intent.action != .expand and intent.action != .shrink)) self.clearExpansions();
        if (intent.action == .shrink and self.expansions.items.len > 0) {
            if (self.editor.language_features) |features| {
                if (features.selection_range_provider.has(self.editor.model)) {
                    const previous = self.expansions.pop().?;
                    defer self.allocator.free(previous);
                    return self.writeSelections(previous);
                }
            }
            self.clearExpansions();
        }
        const positions = if (self.mode == .insert) try self.editor.getSelections(self.allocator) else null;
        defer if (positions) |items| self.allocator.free(items);
        const req = try structure.Request.create(self.allocator, self.editor, positions orelse self.selections.items, intent, self, structureReady);
        self.pending_structure = req;
        req.start();
    }

    fn structureReady(context: *anyopaque, req: *structure.Request, result: ?[]Selection) void {
        const self: *HelixEngine = @ptrCast(@alignCast(context));
        self.pending_structure = null;
        defer req.deinit();
        const out = result orelse return;
        if (req.editor.context != self.editor.context or req.version != self.editor.model.getVersionId() or (self.mode != .insert and !selectionsEqual(req.original, self.selections.items))) return;
        if (out.len == 0) return self.structureMessage(req.intent.unavailable());
        if (selectionsEqual(out, req.original)) return self.structureMessage("Helix: no matching language range");
        self.applyStructure(req, out) catch self.structureMessage("Helix: failed to apply language ranges");
    }

    fn applyStructure(self: *HelixEngine, req: *structure.Request, out: []Selection) !void {
        if (self.mode == .insert) {
            const normalized = try self.normalizeInPlace(out);
            const ranges = try req.arena.allocator().alloc(helixSelection.Range, normalized.len);
            for (normalized, ranges) |sel, *range| range.* = self.selectionRange(sel);
            try self.beginInsertRanges(ranges);
        } else if (req.intent.action == .expand) {
            try self.expansions.ensureUnusedCapacity(self.allocator, 1);
            const saved = try self.allocator.dupe(Selection, req.original);
            errdefer self.allocator.free(saved);
            try self.writeSelections(try self.normalizeInPlace(out));
            self.expansions.appendAssumeCapacity(saved);
            self.expansion_version = req.version;
        } else {
            if (req.intent.action == .around or req.intent.action == .inside) try self.rememberSelections(req.original);
            try self.setMovedSelections(out);
        }
        self.editor.ensureCursorVisible();
        self.ensureCursorInView();
    }

    /// Picker history belongs to the extension registers, across text editors
    /// and previews. Only document pickers need a text control.
    pub fn runWorkbench(registers: *Registers, window: IWindowService, commands: ICommandService, command: Command, repeat: bool) !?[]const u8 {
        switch (command) {
            .file_picker, .file_explorer, .symbol_picker, .workspace_symbol_picker, .command_palette, .workspace_diagnostics_picker, .file_picker_in_current_buffer_directory, .file_picker_in_current_directory, .file_explorer_in_current_buffer_directory, .file_explorer_in_current_directory, .buffer_picker, .jumplist_picker, .changed_file_picker, .diagnostics_picker => registers.last_picker = command,
            else => {},
        }
        switch (command) {
            .file_picker_in_current_buffer_directory, .file_picker_in_current_directory, .file_explorer_in_current_buffer_directory, .file_explorer_in_current_directory, .buffer_picker, .jumplist_picker, .changed_file_picker, .diagnostics_picker, .goto_last_accessed_file, .goto_last_modified_file => {
                const action = std.meta.stringToEnum(modal_host.WindowAction, @tagName(command)) orelse unreachable;
                return window.runModalAction(action, repeat);
            },
            .global_search => _ = try commands.execute("workbench.action.findInFiles"),
            .workspace_diagnostics_picker => _ = try commands.execute("workbench.actions.view.problems"),
            .symbol_picker => _ = try commands.execute("workbench.action.gotoSymbol"),
            .workspace_symbol_picker => _ = try commands.execute("workbench.action.showAllSymbols"),
            .file_picker => _ = try commands.execute("workbench.action.quickOpen"),
            .file_explorer => _ = try commands.execute("workbench.view.explorer"),
            .command_palette => _ = try commands.execute("workbench.action.showCommands"),
            else => return "Helix: command unavailable",
        }
        return null;
    }

    fn dispatchCommand(self: *HelixEngine, requested: Command) !void {
        const command = if (requested == .last_picker)
            self.registers.last_picker orelse return self.structureMessage("Helix: no last picker")
        else
            requested;
        switch (command) {
            .last_picker => unreachable,
            .global_search, .file_picker, .file_explorer, .symbol_picker, .workspace_symbol_picker, .command_palette, .workspace_diagnostics_picker, .file_picker_in_current_buffer_directory, .file_picker_in_current_directory, .file_explorer_in_current_buffer_directory, .file_explorer_in_current_directory, .buffer_picker, .jumplist_picker, .changed_file_picker, .diagnostics_picker, .goto_last_accessed_file, .goto_last_modified_file => {
                if (try runWorkbench(self.registers, self.window, self.commands, command, requested == .last_picker)) |message| self.structureMessage(message);
            },
            .shell_pipe, .shell_pipe_to, .shell_insert_output, .shell_append_output, .shell_keep_pipe => {
                try self.beginPrompt(.command_line);
                self.shell_prompt = command;
            },
            .select_references_to_symbol_under_cursor => try self.structural(.{ .action = .references }),
            .extend_to_word => {
                const mode = std.json.Value{ .string = "extend" };
                if (!try self.commands.executeWithArgument("minecode.action.focusHints", .from(std.json.Value, &mode))) {
                    return self.structureMessage("Helix: word hints unavailable");
                }
            },
            .no_op => {},
            .@"suspend" => _ = try self.commands.execute("workbench.action.suspend"),
            .goto_file_end, .extend_to_file_end => {
                self.recordJump();
                try self.gotoPosition(self.editor.model.getPositionAt(self.modelLength()), command == .extend_to_file_end);
            },
            .extend_to_line_end_newline => try self.gotoLineBoundary(.newline, true),
            .goto_next_paragraph, .goto_prev_paragraph => try self.paragraphMotion(command == .goto_next_paragraph, self.takeCount()),
            .goto_word => {
                const mode = std.json.Value{ .string = "select" };
                if (!try self.commands.executeWithArgument("minecode.action.focusHints", .from(std.json.Value, &mode))) {
                    self.window.setMessage("Helix: goto word unavailable");
                }
            },
            .half_page_up, .half_page_down => try self.scrollView(self.editor.textHeight() / 2, command == .half_page_down, false, self.extendMode()),
            .page_cursor_up, .page_cursor_down => try self.scrollView(self.editor.textHeight(), command == .page_cursor_down, true, self.extendMode()),
            .align_view_middle => try self.editor.centerCursorHorizontally(),
            .goto_next_tabstop => _ = try self.commands.execute("jumpToNextSnippetPlaceholder"),
            .goto_prev_tabstop => _ = try self.commands.execute("jumpToPrevSnippetPlaceholder"),
            .move_parent_node_end => try self.structural(.{ .action = .end }),
            .move_parent_node_start => try self.structural(.{ .action = .start }),
            .extend_parent_node_end => try self.structural(.{ .action = .end, .extend = true }),
            .extend_parent_node_start => try self.structural(.{ .action = .start, .extend = true }),
            .select_next_sibling => try self.structural(.{ .action = .next_sibling }),
            .select_prev_sibling => try self.structural(.{ .action = .prev_sibling }),
            .select_all_siblings => try self.structural(.{ .action = .siblings }),
            .select_all_children => try self.structural(.{ .action = .children }),
            .goto_next_function => try self.structural(.{ .action = .next, .kind = .function, .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_prev_function => try self.structural(.{ .action = .prev, .kind = .function, .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_next_class => try self.structural(.{ .action = .next, .kind = .class, .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_prev_class => try self.structural(.{ .action = .prev, .kind = .class, .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_next_parameter => try self.structural(.{ .action = .next, .kind = .parameter, .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_prev_parameter => try self.structural(.{ .action = .prev, .kind = .parameter, .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_next_comment => try self.structural(.{ .action = .next, .kind = .comment, .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_prev_comment => try self.structural(.{ .action = .prev, .kind = .comment, .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_next_test => try self.structural(.{ .action = .next, .kind = .@"test", .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_prev_test => try self.structural(.{ .action = .prev, .kind = .@"test", .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_next_entry => try self.structural(.{ .action = .next, .kind = .entry, .extend = self.extendMode(), .count = self.takeCount() }),
            .goto_prev_entry => try self.structural(.{ .action = .prev, .kind = .entry, .extend = self.extendMode(), .count = self.takeCount() }),
            .expand_selection => try self.structural(.{ .action = .expand }),
            .shrink_selection => try self.structural(.{ .action = .shrink }),
            .goto_first_diag, .goto_last_diag => try self.diagnosticBoundary(command == .goto_last_diag),
            .goto_first_change, .goto_last_change, .goto_next_change, .goto_prev_change => try self.gotoChange(command, self.takeCount()),
            .make_search_word_bounded => try self.boundSearch(),
            .copy_between_registers => {
                self.cancelRegisterCopy();
                self.register_copy = .source;
            },
            inline .jump_view_left, .jump_view_down, .jump_view_up, .jump_view_right, .hsplit, .vsplit, .rotate_view, .swap_view_left, .swap_view_right, .swap_view_up, .swap_view_down, .wonly, .transpose_view => |action| {
                const mapped = @field(keymap.WindowAction, @tagName(action));
                try mapped.execute(self.window, self.commands);
            },
            .rotate_view_reverse => _ = try self.commands.execute("workbench.action.focusPreviousGroup"),
            .hsplit_new, .vsplit_new, .goto_file_hsplit, .goto_file_vsplit => try self.openSplit(command),
            .hover => _ = try self.commands.execute("editor.action.showHover"),
            .completion => _ = try self.commands.execute("editor.action.triggerSuggest"),
            .signature_help => _ = try self.commands.execute("editor.action.triggerParameterHints"),
            .rename_symbol => _ = try self.commands.execute("editor.action.rename"),
            .code_action => _ = try self.commands.execute("editor.action.codeAction"),
            .goto_next_buffer => try self.window.switchTab(@intCast(self.takeCount())),
            .goto_previous_buffer => try self.window.switchTab(-@as(isize, @intCast(self.takeCount()))),
            .goto_file => try self.gotoFileUnderCursor(),
            .jump_forward => try self.jumpHistory(true, self.takeCount()),
            .jump_backward => try self.jumpHistory(false, self.takeCount()),
            .save_selection => self.recordJump(),
            .wclose => try self.closeActiveGroup(),
            .insert_tab => try self.insertTab(),
            .commit_undo_checkpoint => try self.commitUndoCheckpoint(),
            .toggle_line_comments => try self.toggleComments(),
            .toggle_block_comments => try self.toggleBlockComments(),
            .record_macro => try self.toggleMacroRecording(),
            .replay_macro => try self.replayMacro(self.takeCount()),
            .goto_line_end_newline => try self.gotoLineBoundary(.newline, self.extendMode()),
            .goto_line_start => try self.gotoLineBoundary(.start, self.extendMode()),
            .goto_line_end => try self.gotoLineBoundary(.end, self.extendMode()),
            .goto_first_nonwhitespace => try self.gotoLineBoundary(.first_nonwhitespace, self.extendMode()),
            .goto_line => if (self.count_active) try self.gotoLine(self.takeCount(), false),
            .goto_window_top => try self.gotoPosition(try self.viewportTarget(.top, self.takeCount()), self.extendMode()),
            .goto_window_center => try self.gotoPosition(try self.viewportTarget(.middle, self.takeCount()), self.extendMode()),
            .goto_window_bottom => try self.gotoPosition(try self.viewportTarget(.bottom, self.takeCount()), self.extendMode()),
            .goto_last_modification => if (self.editor.model.getLastEditPosition()) |position| try self.gotoPosition(position, self.extendMode()),
            .page_up => try self.page(false, self.extendMode()),
            .page_down => try self.page(true, self.extendMode()),
            .page_cursor_half_up => try self.halfPage(false, self.extendMode()),
            .page_cursor_half_down => try self.halfPage(true, self.extendMode()),
            .align_view_top => self.alignView(.top),
            .align_view_center => self.alignView(.center),
            .align_view_bottom => self.alignView(.bottom),
            .scroll_up => try self.scrollView(self.takeCount(), false, false, self.extendMode()),
            .scroll_down => try self.scrollView(self.takeCount(), true, false, self.extendMode()),
            .smart_tab => try self.smartTab(),
            .insert_newline => self.editor.dispatchEditorKey(&.{ .key = .enter }),
            .delete_char_backward => self.editor.dispatchEditorKey(&.{ .key = .backspace }),
            .delete_char_forward => self.editor.dispatchEditorKey(&.{ .key = .delete }),
            .delete_word_backward => try self.deleteWordBefore(),
            .delete_word_forward => try self.deleteWordForward(),
            .kill_to_line_start => try self.deleteToLineStart(),
            .kill_to_line_end => try self.deleteToLineEnd(),
            .insert_register => self.pending_insert_register = true,
            .match_brackets => try self.matchBracket(),
            .increment => try self.incrementNumbers(1, self.takeCount()),
            .decrement => try self.incrementNumbers(-1, self.takeCount()),
            .search_selection => try self.searchSelection(false),
            .search_selection_detect_word_boundaries => try self.searchSelection(true),
            .repeat_last_motion => {
                const count = self.takeCount();
                if (self.last_motion) |motion| switch (motion) {
                    // Repeat the captured find with its original count and extend mode.
                    .find => |find| for (0..count) |_| try self.findChar(find.find.char, find.find.forward, find.find.till, find.count, find.extend),
                    .bracket_next, .bracket_prev => for (0..count) |_| try self.gotoDiagnostic(motion == .bracket_next),
                };
            },
            .select_register => self.waiting_register = true,
            .goto_definition => try self.execute("editor.action.revealDefinition"),
            .goto_declaration => try self.execute("editor.action.revealDeclaration"),
            .goto_type_definition => try self.execute("editor.action.goToTypeDefinition"),
            .goto_reference => try self.execute("editor.action.goToReferences"),
            .goto_implementation => try self.execute("editor.action.goToImplementation"),
            .goto_next_diag, .goto_prev_diag => try self.gotoDiagnostic(command == .goto_next_diag),
            .add_newline_above, .add_newline_below => try self.addNewline(command == .add_newline_above),
            .surround_add, .surround_replace, .surround_delete => {
                self.minor_select = self.extendMode();
                const kind: SurroundKind = if (command == .surround_add) .add else if (command == .surround_delete) .delete else .replace;
                self.surround = .{ .kind = kind, .count = if (kind == .add) 1 else self.takeCount() };
                self.mode = switch (kind) {
                    .add => .surround_add,
                    .delete => .surround_delete,
                    .replace => .surround_replace,
                };
            },
            .normal_mode => if (self.mode == .insert) try self.finishInsert() else try self.cancelTransient(),
            .select_mode => try self.enterSelectMode(),
            .exit_select_mode => self.exitSelectMode(),
            .command_mode => try self.beginPrompt(.command_line),
            .insert_mode => try self.enterInsert(.before),
            .append_mode => try self.enterInsert(.after),
            .insert_at_line_start => try self.enterInsert(.line_start),
            .insert_at_line_end => try self.enterInsert(.line_end),
            .open_below => try self.openLine(false, self.takeCount()),
            .open_above => try self.openLine(true, self.takeCount()),
            .select_regex => try self.beginPrompt(.select_regex),
            .split_selection => try self.beginPrompt(.split_regex),
            .align_selections => try self.alignSelections(),
            .trim_selections => try self.trimSelections(),
            .collapse_selection => try self.collapseSelection(),
            .keep_primary_selection => try self.keepPrimary(),
            .copy_selection_on_next_line => try self.copySelection(true),
            .rotate_selections_backward => try self.rotatePrimary(false, self.takeCount()),
            .rotate_selections_forward => try self.rotatePrimary(true, self.takeCount()),
            .select_all => try self.selectAll(),
            .extend_line_below, .extend_line_above, .extend_line, .select_line_above, .select_line_below => try self.selectLines(command, self.takeCount()),
            .extend_to_line_bounds => try self.extendToLineBounds(),
            .join_selections => try self.joinSelections(false),
            .keep_selections => try self.beginPrompt(.keep_selections),
            .format_selections => try self.formatSelections(),
            .split_selection_on_newline => try self.splitSelectionsOnNewlines(),
            .merge_selections => try self.mergeSelections(false),
            .merge_consecutive_selections => try self.mergeSelections(true),
            .flip_selections => try self.flipSelections(),
            .ensure_selections_forward => try self.ensureSelectionsForward(),
            .remove_primary_selection => try self.removePrimary(),
            .copy_selection_on_prev_line => try self.copySelection(false),
            .rotate_selections_first, .rotate_selections_last => try self.selectExtreme(command == .rotate_selections_last),
            .reverse_selection_contents => try self.reorderSelectionContents(.reverse, self.takeOptionalCount()),
            .rotate_selection_contents_backward => try self.reorderSelectionContents(.backward, self.takeOptionalCount()),
            .rotate_selection_contents_forward => try self.reorderSelectionContents(.forward, self.takeOptionalCount()),
            .shrink_to_line_bounds => try self.shrinkToLineBounds(),
            .join_selections_space => try self.joinSelections(true),
            .remove_selections => try self.beginPrompt(.remove_selections),
            .toggle_comments => try self.toggleComments(),
            .search => try self.beginPrompt(.search_forward),
            .rsearch => try self.beginPrompt(.search_backward),
            .delete_selection => try self.deleteSelections(true),
            .delete_selection_noyank => try self.deleteSelections(false),
            .change_selection => try self.changeSelections(true),
            .change_selection_noyank => try self.changeSelections(false),
            .yank, .yank_joined => try self.yankSelections(self.takeRegister(), if (command == .yank) .all else .joined),
            .yank_to_clipboard, .yank_to_primary_clipboard => try self.yankSelections(self.clipboardRegister(command == .yank_to_primary_clipboard), .all),
            .yank_joined_to_clipboard, .yank_joined_to_primary_clipboard => try self.yankSelections(self.clipboardRegister(command == .yank_joined_to_primary_clipboard), .joined),
            .yank_main_selection_to_clipboard, .yank_main_selection_to_primary_clipboard => try self.yankSelections(self.clipboardRegister(command == .yank_main_selection_to_primary_clipboard), .primary),
            .paste_after, .paste_before => try self.paste(self.takeRegister(), command == .paste_after, self.takeCount()),
            .paste_clipboard_after, .paste_clipboard_before => try self.paste(self.clipboardRegister(false), command == .paste_clipboard_after, self.takeCount()),
            .paste_primary_clipboard_after, .paste_primary_clipboard_before => try self.paste(self.clipboardRegister(true), command == .paste_primary_clipboard_after, self.takeCount()),
            .replace_with_yanked => try self.replaceWithYanked(self.takeRegister(), self.takeCount()),
            .replace_selections_with_clipboard, .replace_selections_with_primary_clipboard => try self.replaceWithYanked(self.clipboardRegister(command == .replace_selections_with_primary_clipboard), self.takeCount()),
            .replace => self.pending_replace = true,
            .switch_case => try self.switchCase(.toggle),
            .switch_to_lowercase => try self.switchCase(.lower),
            .switch_to_uppercase => try self.switchCase(.upper),
            .indent => try self.indentSelections(true, self.takeCount()),
            .unindent => try self.indentSelections(false, self.takeCount()),
            .earlier, .undo => try self.undoRedo(false, self.takeCount()),
            .later, .redo => try self.undoRedo(true, self.takeCount()),
            .move_char_left, .extend_char_left => try self.moveChar(false, command == .extend_char_left, self.takeCount()),
            .move_char_right, .extend_char_right => try self.moveChar(true, command == .extend_char_right, self.takeCount()),
            .move_visual_line_down, .extend_visual_line_down => try self.visualLine(true, command == .extend_visual_line_down, self.takeCount()),
            .move_visual_line_up, .extend_visual_line_up => try self.visualLine(false, command == .extend_visual_line_up, self.takeCount()),
            .move_next_sub_word_start, .extend_next_sub_word_start => try self.wordMotion(.next_start, .sub, command == .extend_next_sub_word_start, self.takeCount()),
            .move_next_word_start, .extend_next_word_start => try self.wordMotion(.next_start, .regular, command == .extend_next_word_start, self.takeCount()),
            .move_next_long_word_start, .extend_next_long_word_start => try self.wordMotion(.next_start, .long, command == .extend_next_long_word_start, self.takeCount()),
            .move_prev_sub_word_start, .extend_prev_sub_word_start => try self.wordMotion(.prev_start, .sub, command == .extend_prev_sub_word_start, self.takeCount()),
            .move_prev_word_start, .extend_prev_word_start => try self.wordMotion(.prev_start, .regular, command == .extend_prev_word_start, self.takeCount()),
            .move_prev_long_word_start, .extend_prev_long_word_start => try self.wordMotion(.prev_start, .long, command == .extend_prev_long_word_start, self.takeCount()),
            .move_next_sub_word_end, .extend_next_sub_word_end => try self.wordMotion(.next_end, .sub, command == .extend_next_sub_word_end, self.takeCount()),
            .move_next_word_end, .extend_next_word_end => try self.wordMotion(.next_end, .regular, command == .extend_next_word_end, self.takeCount()),
            .move_next_long_word_end, .extend_next_long_word_end => try self.wordMotion(.next_end, .long, command == .extend_next_long_word_end, self.takeCount()),
            .extend_to_line_start => try self.gotoLineBoundary(.start, true),
            .extend_to_first_nonwhitespace => try self.gotoLineBoundary(.first_nonwhitespace, true),
            .search_next, .extend_search_next => try self.searchAgain(self.takeCount(), true, command == .extend_search_next),
            .search_prev, .extend_search_prev => try self.searchAgain(self.takeCount(), false, command == .extend_search_prev),
            .move_prev_long_word_end, .extend_prev_long_word_end => try self.wordMotion(.prev_end, .long, command == .extend_prev_long_word_end, self.takeCount()),
            .move_prev_sub_word_end, .extend_prev_sub_word_end => try self.wordMotion(.prev_end, .sub, command == .extend_prev_sub_word_end, self.takeCount()),
            .move_prev_word_end, .extend_prev_word_end => try self.wordMotion(.prev_end, .regular, command == .extend_prev_word_end, self.takeCount()),
            .find_next_char, .extend_next_char => self.pending_find = .{ .char = 0, .forward = true, .till = false, .extend = command == .extend_next_char },
            .find_prev_char, .extend_prev_char => self.pending_find = .{ .char = 0, .forward = false, .till = false, .extend = command == .extend_prev_char },
            .find_till_char, .extend_till_char => self.pending_find = .{ .char = 0, .forward = true, .till = true, .extend = command == .extend_till_char },
            .till_prev_char, .extend_till_prev_char => self.pending_find = .{ .char = 0, .forward = false, .till = true, .extend = command == .extend_till_prev_char },
            .select_textobject_around, .select_textobject_inner => {
                self.minor_select = self.extendMode();
                self.mode = .match_mode;
                self.pending_text_object = command == .select_textobject_around;
            },
            .move_line_up, .extend_line_up => try self.lineUp(command == .extend_line_up, self.takeCount()),
            .move_line_down, .extend_line_down => try self.lineDown(command == .extend_line_down, self.takeCount()),
            .extend_to_line_end => try self.gotoLineBoundary(.end, true),
            .goto_file_start, .extend_to_file_start => try self.gotoFileStart(command == .extend_to_file_start),
            .goto_last_line, .extend_to_last_line => try self.gotoLastLine(command == .extend_to_last_line),
            .goto_column, .extend_to_column => try self.gotoColumn(command == .extend_to_column),
        }
    }

    fn handleNormalChar(self: *HelixEngine, char: u21) !bool {
        if (char >= '1' and char <= '9') {
            self.count = self.count * 10 + (char - '0');
            self.count_active = true;
            return true;
        }
        if (char == '0' and self.count_active) {
            self.count = self.count * 10;
            return true;
        }
        // Helix only preserves the vertical desired column across a run of
        // vertical moves.
        if (char != 'j' and char != 'k') self.desired_column = null;

        switch (char) {
            'v' => try self.dispatchCommand(if (self.mode == .select) .normal_mode else .select_mode),
            'h' => try self.dispatchCommand(if (self.extendMode()) .extend_char_left else .move_char_left),
            'l' => try self.dispatchCommand(if (self.extendMode()) .extend_char_right else .move_char_right),
            'j' => try self.dispatchCommand(if (self.extendMode()) .extend_visual_line_down else .move_visual_line_down),
            'k' => try self.dispatchCommand(if (self.extendMode()) .extend_visual_line_up else .move_visual_line_up),
            'w' => try self.dispatchCommand(if (self.extendMode()) .extend_next_word_start else .move_next_word_start),
            'W' => try self.dispatchCommand(if (self.extendMode()) .extend_next_long_word_start else .move_next_long_word_start),
            'b' => try self.dispatchCommand(if (self.extendMode()) .extend_prev_word_start else .move_prev_word_start),
            'B' => try self.dispatchCommand(if (self.extendMode()) .extend_prev_long_word_start else .move_prev_long_word_start),
            'e' => try self.dispatchCommand(if (self.extendMode()) .extend_next_word_end else .move_next_word_end),
            'E' => try self.dispatchCommand(if (self.extendMode()) .extend_next_long_word_end else .move_next_long_word_end),
            'f' => try self.dispatchCommand(if (self.extendMode()) .extend_next_char else .find_next_char),
            'F' => try self.dispatchCommand(if (self.extendMode()) .extend_prev_char else .find_prev_char),
            't' => try self.dispatchCommand(if (self.extendMode()) .extend_till_char else .find_till_char),
            'T' => try self.dispatchCommand(if (self.extendMode()) .extend_till_prev_char else .till_prev_char),
            '0' => try self.dispatchCommand(if (self.extendMode()) .extend_to_line_start else .goto_line_start),
            '^' => try self.dispatchCommand(if (self.extendMode()) .extend_to_first_nonwhitespace else .goto_first_nonwhitespace),
            '|' => try self.dispatchCommand(.shell_pipe),
            '$' => try self.dispatchCommand(.shell_keep_pipe),
            '!' => try self.dispatchCommand(.shell_insert_output),
            'G' => try self.dispatchCommand(.goto_line),
            'g' => {
                self.minor_select = self.extendMode();
                self.mode = .goto_mode;
            },
            'm' => {
                self.minor_select = self.extendMode();
                self.mode = .match_mode;
            },
            '[' => {
                self.minor_select = self.extendMode();
                self.mode = .left_bracket_mode;
            },
            ']' => {
                self.minor_select = self.extendMode();
                self.mode = .right_bracket_mode;
            },
            ' ' => {
                self.minor_select = self.extendMode();
                self.mode = .space_mode;
            },
            'z' => {
                self.minor_select = self.extendMode();
                self.sticky_view = false;
                self.mode = .view_mode;
            },
            'Z' => {
                self.minor_select = self.extendMode();
                self.sticky_view = true;
                // Helix's sticky keymap node clears pending keymap state, so a
                // count typed before `Z` is dropped when entering sticky view
                // mode (unlike the non-sticky `z` prefix).
                self.count = 0;
                self.count_active = false;
                self.mode = .view_mode;
            },
            ':' => try self.dispatchCommand(.command_mode),
            '/' => try self.dispatchCommand(.search),
            '?' => try self.dispatchCommand(.rsearch),
            'n' => try self.dispatchCommand(if (self.extendMode()) .extend_search_next else .search_next),
            'N' => try self.dispatchCommand(if (self.extendMode()) .extend_search_prev else .search_prev),
            '*' => try self.dispatchCommand(.search_selection_detect_word_boundaries),
            's' => try self.dispatchCommand(.select_regex),
            'S' => try self.dispatchCommand(.split_selection),
            'x' => try self.dispatchCommand(.extend_line_below),
            'X' => try self.dispatchCommand(.extend_to_line_bounds),
            'V' => try self.dispatchCommand(.extend_to_line_bounds),
            '%' => try self.dispatchCommand(.select_all),
            ';' => try self.dispatchCommand(.collapse_selection),
            '_' => try self.dispatchCommand(.trim_selections),
            ',' => try self.dispatchCommand(.keep_primary_selection),
            'C' => try self.dispatchCommand(.copy_selection_on_next_line),
            'K' => try self.dispatchCommand(.keep_selections),
            '&' => try self.dispatchCommand(.align_selections),
            '(' => try self.dispatchCommand(.rotate_selections_backward),
            ')' => try self.dispatchCommand(.rotate_selections_forward),
            'd' => try self.dispatchCommand(.delete_selection),
            'c' => try self.dispatchCommand(.change_selection),
            'y' => try self.dispatchCommand(.yank),
            'p' => try self.dispatchCommand(.paste_after),
            'P' => try self.dispatchCommand(.paste_before),
            'R' => try self.dispatchCommand(.replace_with_yanked),
            'r' => try self.dispatchCommand(.replace),
            '~' => try self.dispatchCommand(.switch_case),
            '`' => try self.dispatchCommand(.switch_to_lowercase),
            'i' => try self.dispatchCommand(.insert_mode),
            'a' => try self.dispatchCommand(.append_mode),
            'I' => try self.dispatchCommand(.insert_at_line_start),
            'A' => try self.dispatchCommand(.insert_at_line_end),
            'o' => try self.dispatchCommand(.open_below),
            'O' => try self.dispatchCommand(.open_above),
            '.' => try self.repeatInsert(self.takeCount()),
            'u' => try self.dispatchCommand(.undo),
            'U' => try self.dispatchCommand(.redo),
            '>' => try self.dispatchCommand(.indent),
            '<' => try self.dispatchCommand(.unindent),
            '=' => try self.dispatchCommand(.format_selections),
            'J' => try self.dispatchCommand(.join_selections),
            'q' => try self.dispatchCommand(.replay_macro),
            'Q' => try self.dispatchCommand(.record_macro),
            '"' => try self.dispatchCommand(.select_register),
            else => {},
        }
        return true;
    }

    fn handleCtrl(self: *HelixEngine, char: u21) !bool {
        switch (char) {
            keymap.control.window => {
                self.minor_select = self.extendMode();
                self.mode = .window_mode;
            },
            'z' => {
                // Upstream Helix binds C-z to `suspend`. The TUI-only workbench
                // action routes the stop to the native window.
                try self.dispatchCommand(.@"suspend");
            },
            's' => try self.dispatchCommand(.save_selection),
            'c' => try self.dispatchCommand(.toggle_comments),
            'r' => try self.dispatchCommand(.redo),
            keymap.control.backward => try self.dispatchCommand(.jump_backward),
            keymap.control.forward => try self.dispatchCommand(.jump_forward),
            'a' => try self.dispatchCommand(.increment),
            'x' => try self.dispatchCommand(.decrement),
            keymap.control.half_down => try self.dispatchCommand(.page_cursor_half_down),
            keymap.control.half_up => try self.dispatchCommand(.page_cursor_half_up),
            keymap.control.page_down => try self.dispatchCommand(.page_down),
            keymap.control.page_up => try self.dispatchCommand(.page_up),
            else => {},
        }
        return true;
    }

    fn handleAlt(self: *HelixEngine, char: u21) !bool {
        switch (char) {
            '.' => try self.dispatchCommand(.repeat_last_motion),
            ';' => try self.dispatchCommand(.flip_selections),
            ':' => try self.dispatchCommand(.ensure_selections_forward),
            'u' => try self.dispatchCommand(.earlier),
            'U' => try self.dispatchCommand(.later),
            'b' => try self.dispatchCommand(if (self.extendMode()) .extend_parent_node_start else .move_parent_node_start),
            'e' => try self.dispatchCommand(if (self.extendMode()) .extend_parent_node_end else .move_parent_node_end),
            'n' => try self.dispatchCommand(.select_next_sibling),
            'p' => try self.dispatchCommand(.select_prev_sibling),
            'a' => try self.dispatchCommand(.select_all_siblings),
            'I' => try self.dispatchCommand(.select_all_children),
            'o' => try self.dispatchCommand(.expand_selection),
            'i' => try self.dispatchCommand(.shrink_selection),
            '|' => try self.dispatchCommand(.shell_pipe_to),
            '!' => try self.dispatchCommand(.shell_append_output),
            ',' => try self.dispatchCommand(.remove_primary_selection),
            'C' => try self.dispatchCommand(.copy_selection_on_prev_line),
            'K' => try self.dispatchCommand(.remove_selections),
            '(' => try self.dispatchCommand(.rotate_selection_contents_backward),
            ')' => try self.dispatchCommand(.rotate_selection_contents_forward),
            'J' => try self.dispatchCommand(.join_selections_space),
            'd' => try self.dispatchCommand(.delete_selection_noyank),
            'c' => try self.dispatchCommand(.change_selection_noyank),
            'x' => try self.dispatchCommand(.shrink_to_line_bounds),
            's' => try self.dispatchCommand(.split_selection_on_newline),
            '-' => try self.dispatchCommand(.merge_selections),
            '_' => try self.dispatchCommand(.merge_consecutive_selections),
            '*' => try self.dispatchCommand(.search_selection),
            '`' => try self.dispatchCommand(.switch_to_uppercase),
            else => {},
        }
        return true;
    }

    // ------------------------------------------------------------------
    // Movement primitives
    // ------------------------------------------------------------------

    fn extendMode(self: *const HelixEngine) bool {
        return self.mode == .select or self.minor_select;
    }

    /// Helix `exit_select_mode`: commands that edit through a register leave
    /// select mode and return to normal.
    fn exitSelectMode(self: *HelixEngine) void {
        if (self.mode == .select) self.mode = .normal;
        self.minor_select = false;
    }

    fn primaryHead(self: *HelixEngine) Position {
        return self.editor.getSelection().getPosition();
    }

    fn moveChar(self: *HelixEngine, forward: bool, extend: bool, count: usize) !void {
        const model = self.editor.model;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const steps = @max(count, 1);
        for (selections) |*selection| {
            // Helix `move_horizontally` starts from the block cursor, not the
            // selection head.
            var target = try helixSelection.cursorPosition(model, selection.*);
            for (0..steps) |_| {
                target = if (forward)
                    try helixSelection.nextGraphemePosition(model, target)
                else
                    try helixSelection.prevGraphemePosition(model, target);
            }
            if (extend) {
                selection.* = try helixSelection.putCursorPosition(model, selection.*, target, true);
            } else {
                selection.* = try helixSelection.ensureSelectionInvariants(
                    model,
                    Selection.init(target.lineNumber, target.column, target.lineNumber, target.column),
                );
            }
        }
        try self.setMovedSelections(selections);
    }

    /// Helix `j`/`k`: one visual line at a time. The editor's wrapped-line
    /// movement already collapses the selection when not extending and keeps
    /// the cursor's desired column in `leftoverVisibleColumns`. Collapsing the
    /// selection again from the model selections here would rebuild each
    /// cursor state with a zero desired column, so crossing a short line would
    /// lose the column and pin the following `j`/`k` to that short line.
    /// Upstream recomputes the new position from `old_visual_position` when a
    /// vertical motion cannot change the line, so it is a no-op there. The
    /// clamped wrapped-line move keeps that edge behavior; the arrow-key
    /// `moveWrappedLine` would land on the first/last column instead and clear
    /// the remembered column.
    /// Helix `move_vertically` for j/k (visual lines with soft wrap) and
    /// gj/gk (logical lines). The terminal editor soft-wraps long lines; when
    /// it does, j/k take the visual-line path, and otherwise they move by
    /// model lines. The remembered desired column matches Helix's
    /// `old_visual_position` behavior.
    fn verticalMove(self: *HelixEngine, down: bool, extend: bool, count: usize) !void {
        const model = self.editor.model;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const line_count = model.getLineCount();
        const steps = @max(count, 1);
        var next_desired: ?usize = null;
        for (selections) |*selection| {
            const cursor = try helixSelection.cursorPosition(model, selection.*);
            const current_column = self.desired_column orelse cursor.column;
            const target_line = if (down)
                @min(cursor.lineNumber + steps, line_count)
            else
                @max(cursor.lineNumber -| steps, 1);
            // Helix movement::move_vertically keeps the original range when
            // extending onto the empty line after a final line ending.
            if (extend and target_line == line_count and self.lineMaxColumn(target_line) == 1) continue;
            if (target_line != cursor.lineNumber) {
                const target_column = @min(current_column, self.lineMaxColumn(target_line));
                const target = Position.init(target_line, target_column);
                if (extend) {
                    selection.* = try helixSelection.putCursorPosition(model, selection.*, target, true);
                } else {
                    selection.* = try helixSelection.ensureSelectionInvariants(
                        model,
                        Selection.init(target.lineNumber, target.column, target.lineNumber, target.column),
                    );
                }
            }
            next_desired = if (selections.len == 1) current_column else null;
        }
        self.desired_column = next_desired;
        try self.setMovedSelections(selections);
    }

    fn visualLine(self: *HelixEngine, down: bool, extend: bool, count: usize) !void {
        const line_count = self.editor.model.getLineCount();
        if (self.editor.viewLineCount() <= line_count) {
            // No soft wrapping: model lines are visual lines.
            try self.verticalMove(down, extend, count);
            return;
        }
        // A wrapped document needs the editor's visual-line movement. A
        // non-empty projection must first collapse to the block cursors:
        // MoveOperations.moveDown/up collapse a selection to its range end,
        // which is the anchor of a backward Helix range, not the caret. An
        // empty projection already sits on the block cursor, and assigning it
        // again would rebuild the cursor state with a zero leftover column and
        // lose the desired column before the motion.
        if (!extend) {
            const current = try self.editorSelections();
            defer self.allocator.free(current);
            var needs_collapse = false;
            for (current) |selection| {
                if (!selection.isEmpty()) {
                    needs_collapse = true;
                    break;
                }
            }
            if (needs_collapse) {
                const points = try self.allocator.alloc(Selection, current.len);
                defer self.allocator.free(points);
                for (current, 0..) |selection, index| {
                    const cursor = selection.getPosition();
                    points[index] = Selection.init(cursor.lineNumber, cursor.column, cursor.lineNumber, cursor.column);
                }
                try self.setSelections(points);
            }
        }
        try self.editor.moveWrappedLineClamped(down, extend, count);
        if (!extend) {
            // The editor moved its own cursor state; update the Helix store
            // without assigning the selection back and resetting the cursor.
            const moved = try self.editorSelections();
            defer self.allocator.free(moved);
            try self.adoptMovedSelections(moved);
        }
    }

    fn lineUp(self: *HelixEngine, extend: bool, count: usize) !void {
        try self.verticalMove(false, extend, count);
    }

    fn lineDown(self: *HelixEngine, extend: bool, count: usize) !void {
        try self.verticalMove(true, extend, count);
    }

    const WordMotion = enum { next_start, prev_start, next_end, prev_end };

    fn wordMotion(self: *HelixEngine, motion: WordMotion, kind: WordKind, extend: bool, count: usize) !void {
        const model = self.editor.model;
        var cursor = LineCursor.init(model);
        defer cursor.deinit();
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        for (selections) |*selection| {
            const target = try wordMovePosition(&cursor, selection.*, @max(count, 1), motion, kind);
            if (extend) {
                // Select-mode word motions extend to the result's cursor
                // (Helix `extend_word_impl`).
                const target_cursor = try helixSelection.cursorPosition(model, target);
                selection.* = try helixSelection.putCursorPosition(model, selection.*, target_cursor, true);
            } else {
                selection.* = target;
            }
        }
        try self.setMovedSelections(selections);
    }

    fn gotoPosition(self: *HelixEngine, position: Position, extend: bool) !void {
        const model = self.editor.model;
        const clamped = self.clampPosition(position);
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len == 0) return;
        for (selections) |*selection| {
            if (extend) {
                selection.* = try helixSelection.putCursorPosition(model, selection.*, clamped, true);
            } else {
                selection.* = try helixSelection.ensureSelectionInvariants(
                    model,
                    Selection.init(clamped.lineNumber, clamped.column, clamped.lineNumber, clamped.column),
                );
            }
        }
        try self.setMovedSelections(selections);
    }

    // Helix commands.rs: goto_line_impl and goto_line_without_jumplist. `G`
    // and a counted `gg` (`goto_file_start_impl`) share this jump. A trailing
    // line break makes the final line empty; `goto_line` never jumps there, so
    // the count is clamped to the last line that has content.
    fn gotoLine(self: *HelixEngine, count: usize, extend: bool) !void {
        self.recordJump();
        const model = self.editor.model;
        const line_count = model.getLineCount();
        const max_line = if (model.getLineMaxColumn(line_count) == 1)
            @max(line_count -| 1, 1)
        else
            line_count;
        const line = std.math.clamp(count, 1, max_line);
        const target = Position.init(line, 1);
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        for (selections) |*selection| {
            selection.* = try helixSelection.putCursorPosition(model, selection.*, target, extend);
        }
        try self.setMovedSelections(selections);
    }

    const LineBoundary = enum { start, end, newline, first_nonwhitespace };

    // Helix commands.rs: goto_line_start_impl, goto_line_end_impl and
    // goto_first_nonwhitespace_impl transform every range from its block cursor.
    fn gotoLineBoundary(self: *HelixEngine, boundary: LineBoundary, extend: bool) !void {
        const model = self.editor.model;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        for (selections) |*selection| {
            const cursor = try helixSelection.cursorPosition(model, selection.*);
            const line = cursor.lineNumber;
            const target = switch (boundary) {
                .start => Position.init(line, 1),
                .newline => Position.init(line, model.getLineMaxColumn(line)),
                .end => blk: {
                    const max_col = model.getLineMaxColumn(line);
                    if (max_col <= 1) break :blk Position.init(line, 1);
                    break :blk try helixSelection.prevGraphemePosition(model, Position.init(line, max_col));
                },
                .first_nonwhitespace => blk: {
                    const column = try model.getLineFirstNonWhitespaceColumn(line);
                    if (column == 0) continue;
                    break :blk Position.init(line, column);
                },
            };
            selection.* = try helixSelection.putCursorPosition(model, selection.*, target, extend);
        }
        try self.setMovedSelections(selections);
    }

    // Helix commands.rs: find_char_impl, find_next_char_impl, find_prev_char_impl.
    fn findChar(self: *HelixEngine, char: u21, forward: bool, till: bool, count: usize, extend: bool) !void {
        if (char == 0) return;
        var encoded: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(char, &encoded) catch return;
        var text = try self.modelValue();
        defer text.deinit();
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const updated = try self.allocator.alloc(Selection, selections.len);
        defer self.allocator.free(updated);
        for (selections, 0..) |selection, index| {
            const range = self.selectionRange(selection);
            // Upstream searches by code point, not grapheme. A forward
            // range's head is exclusive, so back up before searching.
            const search_pos = if (range.forward() and !range.isEmpty())
                prevCodepointOffset(text.items, range.head)
            else
                range.head;
            var search_start = if (forward) nextCodepointOffset(text.items, search_pos) else search_pos;
            var found: ?usize = null;
            var remaining = @max(count, 1);
            if (till) {
                const adjacent = if (forward) search_start else prevCodepointOffset(text.items, search_pos);
                if (codepointAt(text.items, adjacent) == char) remaining +|= 1;
            }
            while (remaining > 0) : (remaining -= 1) {
                found = findCharOffset(text.items, search_start, encoded[0..len], forward);
                const match = found orelse break;
                search_start = match + (if (forward) len else 0);
            }
            const target_offset = found orelse {
                updated[index] = selection;
                continue;
            };
            const target = if (till)
                if (forward) prevCodepointOffset(text.items, target_offset) else nextCodepointOffset(text.items, target_offset)
            else
                target_offset;
            const origin = if (extend) range else helixSelection.Range.point(range.cursor(text.items));
            updated[index] = self.selectionFromRange(helixSelection.putCursor(text.items, origin, target, true));
        }
        try self.setNormalizedSelections(updated);
        self.last_motion = .{ .find = .{
            .find = .{ .char = char, .forward = forward, .till = till },
            .count = count,
            .extend = extend,
        } };
    }

    /// Helix `scroll()`: move the viewport by `offset` view lines. With
    /// `sync_cursor` the selection moves by the same amount; otherwise the
    /// primary cursor is only pulled back inside the scrolloff window.
    fn scrollView(self: *HelixEngine, offset: usize, down: bool, sync_cursor: bool, extend: bool) !void {
        const height = self.editor.textHeight();
        const scrolloff = @min(HELIX_SCROLLOFF, (height -| 1) / 2);
        const view_count = self.editor.viewLineCount();
        const top = self.editor.topViewLine();
        const new_top = if (down) @min(top +| offset, view_count) else @max(top -| offset, 1);
        _ = self.editor.setTopViewLine(new_top);
        if (sync_cursor) {
            // Move from Helix's block cursors, preserving the desired column.
            try self.verticalMove(down, extend, offset);
            return;
        }
        const cursor = self.scrollCursorLine();
        if (down) {
            const head = @min(new_top +| scrolloff, view_count);
            if (cursor < head) try self.movePrimaryToViewLine(head, extend);
        } else {
            const head = @min(new_top +| (height -| scrolloff -| 1), view_count);
            if (cursor > head) try self.movePrimaryToViewLine(head, extend);
        }
    }

    fn undoRedo(self: *HelixEngine, redo: bool, count: usize) !void {
        const steps = @max(count, 1);
        for (0..steps) |_| {
            if (redo) {
                try self.editor.redo();
            } else {
                try self.editor.undo();
            }
        }
    }

    fn jumpHistory(self: *HelixEngine, forward: bool, count: usize) !void {
        const history = self.history orelse return;
        const steps = @max(count, 1);
        for (0..steps) |_| {
            const moved = if (forward) try history.goForward() else try history.goBack();
            if (!moved) break;
        }
    }

    fn movePrimaryToViewLine(self: *HelixEngine, view_line: usize, extend: bool) !void {
        const model_line = self.editor.modelLineNumber(view_line);
        const target = Position.init(model_line, 1);
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len == 0) {
            try self.setSelections(&[_]Selection{Selection.init(target.lineNumber, target.column, target.lineNumber, target.column)});
            return;
        }
        const updated = try self.allocator.alloc(Selection, selections.len);
        defer self.allocator.free(updated);
        @memcpy(updated, selections);
        const primary = selections[0];
        updated[0] = if (extend)
            Selection.init(
                primary.getSelectionStart().lineNumber,
                primary.getSelectionStart().column,
                target.lineNumber,
                target.column,
            )
        else
            Selection.init(target.lineNumber, target.column, target.lineNumber, target.column);
        try self.setSelections(updated);
    }

    fn halfPage(self: *HelixEngine, down: bool, extend: bool) !void {
        try self.scrollView(@max(self.editor.textHeight() / 2, 1), down, true, extend);
    }

    fn page(self: *HelixEngine, down: bool, extend: bool) !void {
        // Helix `page_up`/`page_down` scroll a full inner viewport and only
        // move the cursor when it leaves the viewport.
        try self.scrollView(@max(self.editor.textHeight(), 1), down, false, extend);
    }

    /// Reveal the seeded selection with the same scrolloff rule the reference
    /// applies before the first replayed key.
    pub fn revealCursor(self: *HelixEngine) void {
        self.ensureCursorInView();
    }

    /// The editor already holds the projected block cursor or insertion
    /// point. Use its view line even when folding hides more lines than
    /// wrapping adds, as in a diff with collapsed unchanged regions.
    fn scrollCursorLine(self: *HelixEngine) usize {
        return self.editor.cursorViewLine();
    }

    /// Helix `ensure_cursor_in_view` with the configured scrolloff. Called
    /// after every key so cursor motions, edits and jumps keep the same
    /// margins as the reference.
    fn ensureCursorInView(self: *HelixEngine) void {
        const height = self.editor.textHeight();
        if (height == 0) return;
        const scrolloff = @min(HELIX_SCROLLOFF, (height -| 1) / 2);
        const view_count = self.editor.viewLineCount();
        const cursor = self.scrollCursorLine();
        const top = self.editor.topViewLine();
        var next = top;
        if (cursor < top +| scrolloff) {
            next = cursor -| scrolloff;
        } else if (cursor +| scrolloff >= top +| height) {
            next = cursor -| (height -| scrolloff -| 1);
        }
        next = std.math.clamp(next, 1, view_count);
        if (next != top) _ = self.editor.setTopViewLine(next);
    }

    fn recordJump(self: *HelixEngine) void {
        if (self.history) |history| history.recordNavigation();
    }

    // ------------------------------------------------------------------
    // Selection manipulation
    // ------------------------------------------------------------------

    fn takeRegister(self: *HelixEngine) u8 {
        const name = self.selected_register orelse 0;
        self.selected_register = null;
        return name;
    }

    fn cancelRegisterCopy(self: *HelixEngine) void {
        if (self.register_copy == .destination) self.register_copy.destination.deinit(self.allocator);
        self.register_copy = .idle;
    }

    fn copyRegister(self: *HelixEngine, name: u8) !void {
        if (self.register_copy == .source) {
            self.register_copy = .idle;
            const source = try self.readRegister(name) orelse {
                self.window.setMessage("Helix: register is empty");
                return;
            };
            self.register_copy = .{ .destination = source };
            return;
        }
        defer self.cancelRegisterCopy();
        const entries = self.register_copy.destination.entries.items;
        try self.writeSystemRegister(name, entries);
        try self.registers.set(name, entries);
        if (name == '/' and entries.len > 0) {
            try self.last_search.replaceRange(self.allocator, 0, self.last_search.items.len, entries[0].text);
            self.search_is_regex = true;
        }
    }

    fn boundSearch(self: *HelixEngine) !void {
        const name = self.selected_register orelse '/';
        self.selected_register = null;
        var source = try self.readRegister(name) orelse return;
        defer source.deinit(self.allocator);
        if (source.entries.items.len == 0) return;
        const pattern = source.entries.items[0].text;
        const left = std.mem.startsWith(u8, pattern, "\\b");
        const right = std.mem.endsWith(u8, pattern, "\\b");
        if (left and right) return;
        const text = try std.mem.concat(self.allocator, u8, &.{ if (left) "" else "\\b", pattern, if (right) "" else "\\b" });
        defer self.allocator.free(text);
        const entries = [_]RegisterEntry{.{ .text = text }};
        try self.writeSystemRegister(name, &entries);
        try self.registers.set(name, &entries);
        try self.last_search.replaceRange(self.allocator, 0, self.last_search.items.len, text);
        self.search_is_regex = true;
    }

    fn clipboardRegister(self: *HelixEngine, primary: bool) u8 {
        self.selected_register = null;
        return if (primary) '*' else '+';
    }

    /// Helix `Registers::write`: a system register also writes the joined
    /// selection fragments to the host clipboard. Upstream writes the OS line
    /// ending; the engine normalizes fragments to LF, so LF is the separator.
    fn writeSystemRegister(self: *HelixEngine, name: u8, entries: []const RegisterEntry) !void {
        if (!isSystemRegister(name)) return;
        const service = self.clipboard orelse return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        for (entries, 0..) |entry, index| {
            if (index > 0) try text.append(self.allocator, '\n');
            try text.appendSlice(self.allocator, entry.text);
        }
        try service.writeText(text.items);
    }

    /// Helix `Registers::read` for the system registers. The clipboard is the
    /// source of truth; when it still holds the fragments written by the last
    /// yank, the saved entries are reused so a multi-selection paste keeps its
    /// separate fragments. A failed or unsupported read falls back to them.
    fn readRegister(self: *HelixEngine, name: u8) !?Register {
        if (name == '/' and self.last_search.items.len != 0) {
            var search = Register.init(self.allocator);
            errdefer search.deinit(self.allocator);
            try search.set(self.allocator, &.{.{ .text = self.last_search.items }});
            return search;
        }
        const saved = self.registers.get(name);
        if (!isSystemRegister(name)) {
            return if (saved) |register| try register.clone(self.allocator) else null;
        }
        const service = self.clipboard orelse {
            return if (saved) |register| try register.clone(self.allocator) else null;
        };
        const contents = service.readText(self.allocator) catch {
            return if (saved) |register| try register.clone(self.allocator) else null;
        };
        defer self.allocator.free(contents);
        if (saved) |register| {
            if (registerMatchesContents(register, contents)) return try register.clone(self.allocator);
        }
        var register = Register.init(self.allocator);
        errdefer register.deinit(self.allocator);
        if (contents.len > 0) {
            const text = try self.allocator.dupe(u8, contents);
            errdefer self.allocator.free(text);
            try register.entries.append(register.allocator, .{ .text = text });
        }
        return register;
    }

    // Helix extend_line_impl grows the outer bounds. select_line_impl
    // moves the head line relative to the anchor and can reverse direction.
    fn selectLines(self: *HelixEngine, command: Command, count: usize) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len == 0) return;
        const above = switch (command) {
            .extend_line => selections[0].getDirection() == .RTL,
            .extend_line_above, .select_line_above => true,
            else => false,
        };
        const select = command == .select_line_above or command == .select_line_below;
        const primary = documentOrder(selections);
        var remaining = count;
        for (selections) |*selection| {
            const lines = helixSelection.lineRange(selection.*);
            const start = self.lineStartOffset(lines.first);
            const end = self.lineStartOffset(lines.last + 1);
            const range = self.selectionRange(selection.*);
            const full = range.from() == start and range.upper() == end;
            if (!select) {
                const amount = if (full) count else count -| 1;
                selection.* = self.selectionFromRange(if (above)
                    .{ .anchor = end, .head = self.lineStartOffset(@max(1, lines.first -| amount)) }
                else
                    .{ .anchor = start, .head = self.lineStartOffset(lines.last + 1 +| amount) });
                continue;
            }
            if (!full) remaining -|= 1;
            const anchor = if (range.forward()) lines.first else lines.last;
            const current = if (range.forward()) lines.last else lines.first;
            const head = if (above) @max(1, current -| remaining) else current +| remaining;
            const reverse = head < anchor or (above and head == anchor);
            selection.* = self.selectionFromRange(.{
                .anchor = self.lineStartOffset(anchor + @as(usize, @intFromBool(reverse))),
                .head = self.lineStartOffset(head +| @as(usize, @intFromBool(!reverse))),
            });
        }
        primaryFirst(Selection, selections, primary);
        try self.setMovedSelections(selections);
    }

    // Only an actual line ending is empty for paragraph motion. A line
    // containing spaces and the point after a final newline are distinct.
    fn paragraphBreak(self: *HelixEngine, line: usize) bool {
        return line < self.editor.model.getLineCount() and self.lineMaxColumn(line) == 1;
    }

    fn paragraphMotion(self: *HelixEngine, forward: bool, count: usize) !void {
        const model = self.editor.model;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const last = model.getLineCount();
        for (selections) |*selection| {
            const cursor = try helixSelection.cursorPosition(model, selection.*);
            var line = cursor.lineNumber;
            const empty = self.paragraphBreak(line);
            var anchor = selection.getPosition();
            if (forward) {
                if (empty and !self.paragraphBreak(line + 1)) {
                    line += 1;
                } else anchor = cursor;
                for (0..count) |_| {
                    if (line > last) break;
                    while (line <= last and !self.paragraphBreak(line)) line += 1;
                    while (self.paragraphBreak(line)) line += 1;
                }
            } else {
                if (line > 1 and !empty and self.paragraphBreak(line - 1)) {
                    if (cursor.column == 1) anchor = cursor else line += 1;
                }
                for (0..count) |_| {
                    if (line <= 1) break;
                    while (line > 1 and self.paragraphBreak(line - 1)) line -= 1;
                    while (line > 1 and !self.paragraphBreak(line - 1)) line -= 1;
                }
            }
            const head = model.getPositionAt(self.lineStartOffset(line));
            if (self.extendMode()) anchor = (try helixSelection.putCursorPosition(model, selection.*, head, true)).getSelectionStart();
            selection.* = Selection.fromPositions(anchor, head);
        }
        try self.setMovedSelections(selections);
    }

    /// Offset of the start of a 1-based model line; one past the last line is
    /// the end of the document (Helix `line_to_char`).
    fn lineStartOffset(self: *HelixEngine, line: usize) usize {
        const line_count = self.editor.model.getLineCount();
        if (line > line_count) return self.modelLength();
        return self.editor.model.getOffsetAt(Position.init(line, 1));
    }

    /// Helix `goto_last_line`/`goto_line` skip a trailing blank line instead
    /// of landing on the empty line created by a final newline.
    fn lastContentLine(self: *HelixEngine) usize {
        const line_count = self.editor.model.getLineCount();
        if (line_count <= 1) return 1;
        const content = self.editor.model.getLineContent(line_count) catch return line_count;
        defer content.deinit();
        return if (content.items.len == 0) line_count - 1 else line_count;
    }

    fn extendToLineBounds(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const updated = try self.allocator.alloc(Selection, selections.len);
        defer self.allocator.free(updated);
        for (selections, 0..) |selection, index| {
            const range = try self.lineBoundsRange(selection, true);
            // Helix preserves the range direction (`with_direction`), so the
            // block cursor stays at the original end of a backward selection.
            updated[index] = if (selection.getDirection() == .RTL)
                Selection.init(range.endLineNumber, range.endColumn, range.startLineNumber, range.startColumn)
            else
                Selection.init(range.startLineNumber, range.startColumn, range.endLineNumber, range.endColumn);
        }
        try self.setNormalizedSelections(updated);
    }

    // Helix shrink_to_line_bounds leaves single-line selections untouched
    // and excludes partial first and last lines from multiline selections.
    fn shrinkToLineBounds(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        for (selections) |*selection| {
            const lines = helixSelection.lineRange(selection.*);
            if (lines.first == lines.last) continue;
            const range = self.selectionRange(selection.*);
            var start = self.lineStartOffset(lines.first);
            var end = self.lineStartOffset(lines.last + 1);
            if (start != range.from()) start = self.lineStartOffset(lines.first + 1);
            if (end != range.upper()) end = self.lineStartOffset(lines.last);
            selection.* = self.selectionFromRange(if (range.forward())
                .{ .anchor = start, .head = end }
            else
                .{ .anchor = end, .head = start });
        }
        try self.setNormalizedSelections(selections);
    }

    fn selectAll(self: *HelixEngine) !void {
        const line_count = self.editor.model.getLineCount();
        try self.setSelections(&[_]Selection{Selection.init(1, 1, line_count, self.lineMaxColumn(line_count))});
    }

    fn collapseSelection(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        for (selections) |*selection| {
            // Helix `collapse_selection` collapses to the block cursor.
            const position = self.selectionCursor(selection.*);
            selection.* = Selection.init(position.lineNumber, position.column, position.lineNumber, position.column);
        }
        try self.setMovedSelections(selections);
    }

    // commands::select_mode widens an empty EOF point to the last grapheme.
    fn enterSelectMode(self: *HelixEngine) !void {
        const model = self.editor.model;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const line_count = model.getLineCount();
        const eof = Position.init(line_count, self.lineMaxColumn(line_count));
        const has_content = line_count > 1 or eof.column > 1;
        if (has_content) {
            for (selections) |*selection| {
                if (!selection.isEmpty() or !selection.getPosition().equals(eof)) continue;
                const prev = try helixSelection.prevGraphemePosition(model, eof);
                selection.* = Selection.init(prev.lineNumber, prev.column, eof.lineNumber, eof.column);
                try self.setMovedSelections(selections);
                break;
            }
        }
        self.mode = .select;
    }

    fn flipSelections(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const updated = try self.allocator.alloc(Selection, selections.len);
        defer self.allocator.free(updated);
        for (selections, 0..) |selection, index| {
            const anchor = selection.getSelectionStart();
            const head = selection.getPosition();
            updated[index] = Selection.init(head.lineNumber, head.column, anchor.lineNumber, anchor.column);
        }
        try self.setNormalizedSelections(updated);
    }

    fn ensureSelectionsForward(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const updated = try self.allocator.alloc(Selection, selections.len);
        defer self.allocator.free(updated);
        for (selections, 0..) |selection, index| {
            updated[index] = Selection.init(
                selection.startLineNumber,
                selection.startColumn,
                selection.endLineNumber,
                selection.endColumn,
            );
        }
        try self.setNormalizedSelections(updated);
    }

    fn keepPrimary(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len == 0) return;
        try self.setNormalizedSelections(selections[0..1]);
    }

    fn removePrimary(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len <= 1) {
            self.window.setMessage("no selections remaining");
            return;
        }
        try self.setNormalizedSelections(selections[1..]);
    }

    // The host puts the primary selection first. Helix indexes selections
    // in document order, keeping the primary index separately.
    fn documentOrder(selections: []Selection) usize {
        if (selections.len < 2) return 0;
        const primary = selections[0].getStartPosition();
        const lessThan = struct {
            fn call(_: void, a: Selection, b: Selection) bool {
                return a.getStartPosition().isBefore(b.getStartPosition());
            }
        }.call;
        std.mem.sort(Selection, selections, {}, lessThan);
        for (selections, 0..) |selection, i| {
            if (!selection.getStartPosition().isBefore(primary)) return i;
        }
        unreachable;
    }

    fn primaryFirst(comptime T: type, items: []T, index: usize) void {
        if (index == 0) return;
        const primary = items[index];
        std.mem.copyBackwards(T, items[1 .. index + 1], items[0..index]);
        items[0] = primary;
    }

    fn selectExtreme(self: *HelixEngine, last: bool) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len <= 1) return;
        _ = documentOrder(selections);
        if (last) primaryFirst(Selection, selections, selections.len - 1);
        try self.setSelections(selections);
    }

    fn rotatePrimary(self: *HelixEngine, forward: bool, count: usize) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len <= 1) return;
        const current = documentOrder(selections);
        const step = if (forward) count % selections.len else selections.len -| count;
        primaryFirst(Selection, selections, (current + step) % selections.len);
        try self.setSelections(selections);
    }

    fn isLinewiseRange(self: *HelixEngine, selection: Selection) bool {
        return self.isLinewiseSelection(selection);
    }

    /// Helix `align_selections`: pad the text before each selection so the
    /// cursor columns line up within each selection column group.
    fn alignSelections(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        if (normalized.len <= 1) return;

        const Group = struct { max_column: usize = 0, indices: std.ArrayList(usize) };
        var groups: std.ArrayList(Group) = .empty;
        defer {
            for (groups.items) |*group| group.indices.deinit(self.allocator);
            groups.deinit(self.allocator);
        }
        var column_index: usize = 0;
        var previous_line: usize = 0;
        for (normalized, 0..) |selection, index| {
            const cursor = self.selectionCursor(selection);
            if (index > 0 and cursor.lineNumber == previous_line) {
                column_index += 1;
            } else {
                column_index = 0;
            }
            previous_line = cursor.lineNumber;
            if (column_index >= groups.items.len) {
                try groups.append(self.allocator, .{ .indices = std.ArrayList(usize).empty });
            }
            const group = &groups.items[column_index];
            try group.indices.append(self.allocator, index);
            group.max_column = @max(group.max_column, cursor.column);
        }

        const Padding = struct { offset: usize, len: usize };
        var padding_edits: std.ArrayList(Padding) = .empty;
        defer padding_edits.deinit(self.allocator);
        const starts = try self.allocator.alloc(usize, normalized.len);
        defer self.allocator.free(starts);
        for (normalized, 0..) |selection, index| {
            starts[index] = self.editor.model.getOffsetAt(selection.getStartPosition());
        }

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }
        for (groups.items) |group| {
            for (group.indices.items) |index| {
                const selection = normalized[index];
                const cursor = self.selectionCursor(selection);
                if (cursor.column >= group.max_column) continue;
                const padding = group.max_column - cursor.column;
                const spaces = try self.allocator.alloc(u8, padding);
                @memset(spaces, ' ');
                errdefer self.allocator.free(spaces);
                try owned.append(self.allocator, spaces);
                const start = selection.getStartPosition();
                try padding_edits.append(self.allocator, .{ .offset = starts[index], .len = padding });
                try edits.append(self.allocator, .{
                    .range = Range.fromPositions(start, start),
                    .text = spaces,
                });
            }
        }
        if (edits.items.len == 0) return;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .cursor_start);

        // Helix maps the original selections through the padding changes; the
        // inserted spaces land before the selection, so every padding edit at
        // or before a selection start shifts that selection right.
        const changes = try self.allocator.alloc(helixSelection.Change, padding_edits.items.len);
        defer self.allocator.free(changes);
        for (padding_edits.items, changes) |padding, *change| {
            change.* = .{ .start = padding.offset, .end = padding.offset, .inserted_len = padding.len };
        }
        std.mem.sortUnstable(helixSelection.Change, changes, {}, helixSelection.Change.lessThan);
        var mapper = try helixSelection.OffsetMapper.init(self.allocator, changes);
        defer mapper.deinit(self.allocator);
        const model = self.editor.model;
        const max_len = self.modelLength();
        const updated = try self.allocator.alloc(Selection, normalized.len);
        defer self.allocator.free(updated);
        for (normalized, 0..) |_, index| {
            const offset = @min(mapper.mapOffset(starts[index], .after), max_len);
            const pos = model.getPositionAt(offset);
            updated[index] = try helixSelection.ensureSelectionInvariants(
                model,
                Selection.init(pos.lineNumber, pos.column, pos.lineNumber, pos.column),
            );
        }
        try self.setMovedSelections(updated);
    }

    /// Helix `rotate_selection_contents_*`: rotate the text fragments among
    /// the selections. Without a count the whole set is one group.
    fn reorderSelectionContents(self: *HelixEngine, strategy: enum { forward, backward, reverse }, group_count: ?usize) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        if (normalized.len <= 1) return;

        const primary = documentOrder(normalized);
        const ranges = try self.allocator.alloc(Range, normalized.len);
        defer self.allocator.free(ranges);
        const texts = try self.allocator.alloc([]u8, normalized.len);
        var initialized: usize = 0;
        defer {
            for (texts[0..initialized]) |text| self.allocator.free(text);
            self.allocator.free(texts);
        }
        for (normalized, 0..) |selection, index| {
            ranges[index] = Range.init(
                selection.startLineNumber,
                selection.startColumn,
                selection.endLineNumber,
                selection.endColumn,
            );
            texts[index] = try self.rangeText(ranges[index]);
            initialized += 1;
        }

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        const len = normalized.len;
        const group = std.math.clamp(group_count orelse len, 1, len);
        var start: usize = 0;
        while (start < len) : (start += group) {
            const end = @min(start + group, len);
            const count = end - start;
            for (start..end) |index| {
                const local = index - start;
                const source = switch (strategy) {
                    .forward => start + (local + count - 1) % count,
                    .backward => start + (local + 1) % count,
                    .reverse => end - 1 - local,
                };
                try edits.append(self.allocator, .{
                    .range = ranges[index],
                    .text = texts[source],
                    .reverse_selection = normalized[index].getDirection() == .RTL,
                });
            }
        }
        primaryFirst(PendingEdit, edits.items, primary);
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .inserted_range);
    }

    // ------------------------------------------------------------------
    // Registers and editing
    // ------------------------------------------------------------------

    fn setRegisterFromRanges(self: *HelixEngine, register: u8, ranges: []const Range, joined: bool) !bool {
        if (register == '_') return false;
        var fragments = Register.init(self.allocator);
        defer fragments.deinit(self.allocator);
        try fragments.entries.ensureTotalCapacity(self.allocator, ranges.len);
        for (ranges) |range| {
            if (range.isEmpty()) continue;
            fragments.entries.appendAssumeCapacity(.{ .text = try self.rangeText(range) });
        }
        if (fragments.entries.items.len == 0) return false;
        // A joined yank stores one entry even when pasted at many cursors.
        var combined: ArrayList(u8) = .empty;
        defer combined.deinit(self.allocator);
        const entries: []const RegisterEntry = if (joined) blk: {
            const eol: []const u8 = if (self.editor.model.getEOL() == .CRLF) "\r\n" else "\n";
            for (fragments.entries.items) |entry| {
                if (combined.items.len != 0) try combined.appendSlice(self.allocator, eol);
                try combined.appendSlice(self.allocator, entry.text);
            }
            break :blk &.{.{ .text = combined.items }};
        } else fragments.entries.items;
        try self.writeSystemRegister(register, entries);
        try self.registers.set(register, entries);
        return true;
    }

    fn deleteSelections(self: *HelixEngine, yank: bool) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(self.allocator);

        for (normalized) |selection| {
            const range = try self.effectiveRange(selection);
            if (range.isEmpty()) continue;
            try ranges.append(self.allocator, range);
            try edits.append(self.allocator, .{ .range = range, .text = "" });
        }
        if (yank) {
            _ = try self.setRegisterFromRanges(self.takeRegister(), ranges.items, false);
        }
        if (edits.items.len > 0) {
            self.beginUndoGroup();
            defer self.endUndoGroup();
            try self.applyEditBatch(edits.items, .cursor_start);
        }
        // Helix maps the deleted selection through the change and normalizes
        // it; the block cursor becomes a one-grapheme selection.
        const updated = try self.getSelections();
        defer self.allocator.free(updated);
        try self.setNormalizedSelections(updated);
        if (self.mode == .select) self.mode = .normal;
        self.minor_select = false;
    }

    fn changeSelections(self: *HelixEngine, yank: bool) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(self.allocator);

        for (normalized) |selection| {
            const range = try self.effectiveRange(selection);
            if (range.isEmpty()) continue;
            try ranges.append(self.allocator, range);
            try edits.append(self.allocator, .{ .range = range, .text = "" });
        }
        if (yank) {
            _ = try self.setRegisterFromRanges(self.takeRegister(), ranges.items, false);
        }

        var all_linewise = normalized.len > 0;
        for (normalized) |selection| {
            if (!self.isLinewiseSelection(selection)) all_linewise = false;
        }

        self.beginUndoGroup();
        var keep = false;
        defer if (!keep) self.endUndoGroup();
        if (edits.items.len > 0) try self.applyEditBatch(edits.items, .cursor_start);

        // Helix `change_selection` on whole lines replaces the lines with a
        // new empty line above the following content (`open(Above)`); other
        // changes enter insert mode at the collapsed deletion point.
        if (all_linewise) {
            var open_edits: ArrayList(PendingEdit) = .empty;
            defer open_edits.deinit(self.allocator);
            const after_delete = try self.editorSelections();
            defer self.allocator.free(after_delete);
            for (after_delete) |selection| {
                const position = Position.init(selection.getPosition().lineNumber, 1);
                try open_edits.append(self.allocator, .{ .range = Range.fromPositions(position, position), .text = "\n" });
            }
            if (open_edits.items.len > 0) try self.applyEditBatch(open_edits.items, .cursor_start);
        }

        const opened = try self.editorSelections();
        defer self.allocator.free(opened);
        const insert_ranges = try self.allocator.alloc(helixSelection.Range, opened.len);
        defer self.allocator.free(insert_ranges);
        for (opened, 0..) |selection, index| {
            const offset = self.editor.model.getOffsetAt(selection.getPosition());
            insert_ranges[index] = helixSelection.Range.point(offset);
        }
        try self.beginInsertRanges(insert_ranges);
        try self.startInsertTracking();
        self.insert_restore_cursor = false;
        self.last_insert_entry = .change;
        self.mode = .insert;
        self.insert_group = true;
        self.resetInsertRecording();
        self.resetPending();
        keep = true;
    }

    fn yankSelections(self: *HelixEngine, name: u8, kind: enum { all, joined, primary }) !void {
        defer self.exitSelectMode();
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);

        // Helix yanks fragments in document order. Minecode keeps the
        // primary range at index zero, including when it is the last one.
        if (normalized.len == 0) return;
        const selected = if (kind == .primary) normalized[0..1] else normalized;
        _ = documentOrder(selected);
        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(self.allocator);
        for (selected) |selection| {
            try ranges.append(self.allocator, try self.effectiveRange(selection));
        }
        if (try self.setRegisterFromRanges(name, ranges.items, kind == .joined)) self.editor.flashRanges(ranges.items);
    }

    fn paste(self: *HelixEngine, name: u8, after: bool, count: usize) !void {
        defer self.exitSelectMode();
        var loaded = (try self.readRegister(name)) orelse return;
        defer loaded.deinit(self.allocator);
        const register = &loaded;
        if (register.entries.items.len == 0) return;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }

        // commands::paste_impl treats all entries as linewise if any
        // fragment ends in a line ending. Paste the fragments verbatim at EOF.
        const linewise = for (register.entries.items) |entry| {
            if (hasTrailingLineEnding(entry.text)) break true;
        } else false;
        const primary = documentOrder(normalized);
        try owned.ensureTotalCapacity(self.allocator, normalized.len);
        for (normalized, 0..) |selection, index| {
            const entry = register.entries.items[@min(index, register.entries.items.len - 1)];
            const repeated = try self.repeatText(entry.text, count);
            owned.appendAssumeCapacity(repeated);
            const range = self.selectionRange(selection);
            const offset = if (linewise) blk: {
                const lines = helixSelection.lineRange(selection);
                break :blk self.lineStartOffset(if (after) lines.last + 1 else lines.first);
            } else if (after) range.upper() else range.from();
            const position = self.editor.model.getPositionAt(offset);
            try edits.append(self.allocator, .{
                .range = Range.fromPositions(position, position),
                .text = repeated,
                .reverse_selection = !range.forward(),
            });
        }
        // Normal mode selects the pasted text. Select mode maps the
        // original directed ranges through the insertion transaction.
        if (self.mode == .select) {
            const changes = try self.allocator.alloc(helixSelection.Change, edits.items.len);
            defer self.allocator.free(changes);
            for (edits.items, changes) |edit, *change| {
                const start = self.editor.model.getOffsetAt(edit.range.startPosition());
                change.* = .{ .start = start, .end = start, .inserted_len = edit.text.len };
            }
            primaryFirst(Selection, normalized, primary);
            return self.applyMappedEdits(normalized, edits.items, changes);
        }
        primaryFirst(PendingEdit, edits.items, primary);
        if (edits.items.len == 0) return;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .inserted_range);
    }

    /// Helix `paste_impl::map_value`: repeat the register text `count` times.
    fn repeatText(self: *HelixEngine, text: []const u8, count: usize) ![]u8 {
        const copies = @max(count, 1);
        const output = try self.allocator.alloc(u8, text.len * copies);
        for (0..copies) |index| @memcpy(output[index * text.len ..][0..text.len], text);
        return output;
    }

    fn replaceWithYanked(self: *HelixEngine, name: u8, count: usize) !void {
        defer self.exitSelectMode();
        var loaded = (try self.readRegister(name)) orelse return;
        defer loaded.deinit(self.allocator);
        const register = &loaded;
        if (register.entries.items.len == 0) return;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }
        const primary = documentOrder(normalized);
        try owned.ensureTotalCapacity(self.allocator, normalized.len);
        for (normalized, 0..) |selection, index| {
            const entry = register.entries.items[@min(index, register.entries.items.len - 1)];
            const range = try self.effectiveRange(selection);
            if (range.isEmpty()) continue;
            const text = try self.repeatText(entry.text, count);
            owned.appendAssumeCapacity(text);
            try edits.append(self.allocator, .{ .range = range, .text = text, .reverse_selection = selection.getDirection() == .RTL });
        }
        if (edits.items.len == 0) return;
        if (primary < edits.items.len) primaryFirst(PendingEdit, edits.items, primary);
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .inserted_range);
    }

    fn replaceChars(self: *HelixEngine, char: u21) !void {
        defer self.exitSelectMode();
        var encoded: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(char, &encoded) catch return;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }
        for (normalized) |selection| {
            const range = try self.effectiveRange(selection);
            if (range.isEmpty()) continue;
            const text = try self.rangeText(range);
            defer self.allocator.free(text);
            var replacement: std.ArrayList(u8) = .empty;
            errdefer replacement.deinit(self.allocator);
            // Helix maps each grapheme of the selection to the replacement
            // character, including line endings.
            var index: usize = 0;
            while (index < text.len) {
                try replacement.appendSlice(self.allocator, encoded[0..len]);
                index = helixSelection.nextGraphemeBoundary(text, index);
            }
            const slice = try replacement.toOwnedSlice(self.allocator);
            try owned.append(self.allocator, slice);
            try edits.append(self.allocator, .{ .range = range, .text = slice });
        }
        if (edits.items.len == 0) return;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .inserted_range);
    }

    const CaseChange = enum { toggle, lower, upper };

    fn switchCase(self: *HelixEngine, change: CaseChange) !void {
        defer self.exitSelectMode();
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }
        for (normalized) |selection| {
            const range = try self.effectiveRange(selection);
            const text = try self.rangeText(range);
            defer self.allocator.free(text);
            for (text) |*byte| {
                switch (change) {
                    .toggle => {
                        if (std.ascii.isLower(byte.*)) {
                            byte.* = std.ascii.toUpper(byte.*);
                        } else if (std.ascii.isUpper(byte.*)) {
                            byte.* = std.ascii.toLower(byte.*);
                        }
                    },
                    .lower => byte.* = std.ascii.toLower(byte.*),
                    .upper => byte.* = std.ascii.toUpper(byte.*),
                }
            }
            const copy = try self.allocator.dupe(u8, text);
            try owned.append(self.allocator, copy);
            try edits.append(self.allocator, .{ .range = range, .text = copy });
        }
        if (edits.items.len == 0) return;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .inserted_range);
    }

    // ------------------------------------------------------------------
    // Insert mode
    // ------------------------------------------------------------------

    const InsertKind = enum { before, after, line_start, line_end };

    /// Enter insert mode with the given Helix insert-mode ranges: remember
    /// them for the Esc transition and project the insert cursor to the editor
    /// as point selections.
    fn beginInsertRanges(self: *HelixEngine, ranges: []const helixSelection.Range) !void {
        const model = self.editor.model;
        const length = self.modelLength();
        self.insert_ranges.clearRetainingCapacity();
        try self.insert_ranges.ensureTotalCapacity(self.allocator, ranges.len);
        const points = try self.allocator.alloc(Selection, ranges.len);
        defer self.allocator.free(points);
        for (ranges, 0..) |range, index| {
            const anchor_pos = model.getPositionAt(@min(range.anchor, length));
            const head_pos = model.getPositionAt(@min(range.head, length));
            const ensured_sel = try helixSelection.ensureSelectionInvariants(
                model,
                Selection.init(anchor_pos.lineNumber, anchor_pos.column, head_pos.lineNumber, head_pos.column),
            );
            const ensured = self.selectionRange(ensured_sel);
            self.insert_ranges.appendAssumeCapacity(ensured);
            const cursor = try helixSelection.cursorPosition(model, ensured_sel);
            points[index] = Selection.init(cursor.lineNumber, cursor.column, cursor.lineNumber, cursor.column);
        }
        // Insertion points are editor state, not the Helix range set; the
        // pre-insert ranges stay in the engine until Esc projects the final
        // selection.
        try self.editor.setSelections(points);
    }

    fn enterInsert(self: *HelixEngine, kind: InsertKind) !void {
        const model = self.editor.model;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        // Helix `append_mode` makes room at the end of the document before
        // entering insert mode, so `a` on the final grapheme appends a line
        // ending even before any text is typed.
        const line_count = model.getLineCount();
        const eof = Position.init(line_count, self.lineMaxColumn(line_count));
        const has_content = line_count > 1 or eof.column > 1;
        if (kind == .after and has_content) {
            var at_end = false;
            for (selections) |selection| {
                if (!selection.isEmpty() and selection.getEndPosition().equals(eof)) {
                    at_end = true;
                    break;
                }
            }
            if (at_end) {
                const cursors = try self.allocator.alloc(Position, selections.len);
                defer self.allocator.free(cursors);
                for (selections, 0..) |selection, index| cursors[index] = selection.getPosition();
                try self.editor.applyEdits(&.{.{ .range = Range.fromPositions(eof, eof), .text = "\n" }}, cursors);
            }
        }
        // Preserve selection order: index 0 is Helix's primary selection.
        self.insert_ranges.clearRetainingCapacity();
        try self.insert_ranges.ensureTotalCapacity(self.allocator, selections.len);
        const points = try self.allocator.alloc(Selection, selections.len);
        defer self.allocator.free(points);
        for (selections, 0..) |selection, index| {
            const ensured_in = try helixSelection.ensureSelectionInvariants(model, selection);
            const target_sel = switch (kind) {
                // Helix `insert_mode` reverses the selection.
                .before => blk: {
                    const start = ensured_in.getStartPosition();
                    const end = ensured_in.getEndPosition();
                    break :blk Selection.init(end.lineNumber, end.column, start.lineNumber, start.column);
                },
                // Helix `append_mode` extends the selection one grapheme
                // forward; Esc later restores the cursor.
                .after => blk: {
                    const start = ensured_in.getStartPosition();
                    const next_end = try helixSelection.nextGraphemePosition(model, ensured_in.getEndPosition());
                    break :blk Selection.init(start.lineNumber, start.column, next_end.lineNumber, next_end.column);
                },
                // Helix `insert_with_indent` moves to the first non-blank
                // (line start) or line end, then ensures invariants.
                .line_start => blk: {
                    const cursor = try helixSelection.cursorPosition(model, ensured_in);
                    const pos = self.firstNonBlank(cursor.lineNumber);
                    break :blk Selection.init(pos.lineNumber, pos.column, pos.lineNumber, pos.column);
                },
                .line_end => blk: {
                    const cursor = try helixSelection.cursorPosition(model, ensured_in);
                    const pos = self.lineEndPosition(cursor.lineNumber);
                    break :blk Selection.init(pos.lineNumber, pos.column, pos.lineNumber, pos.column);
                },
            };
            const final_sel = try helixSelection.ensureSelectionInvariants(model, target_sel);
            self.insert_ranges.appendAssumeCapacity(self.selectionRange(final_sel));
            const cursor = try helixSelection.cursorPosition(model, final_sel);
            points[index] = Selection.init(cursor.lineNumber, cursor.column, cursor.lineNumber, cursor.column);
        }
        self.beginUndoGroup();
        errdefer self.endUndoGroup();
        try self.editor.setSelections(points);
        try self.startInsertTracking();
        self.insert_restore_cursor = kind == .after;
        self.last_insert_entry = switch (kind) {
            .before => .insert,
            .after => .append,
            .line_start => .line_start,
            .line_end => .line_end,
        };
        self.mode = .insert;
        self.insert_group = true;
        self.resetInsertRecording();
        self.resetPending();
    }

    fn openLine(self: *HelixEngine, above: bool, count: usize) !void {
        const model = self.editor.model;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        const copies = @max(count, 1);
        const eol: []const u8 = if (model.getEOL() == .CRLF) "\r\n" else "\n";
        self.beginUndoGroup();
        errdefer self.endUndoGroup();

        var ranges: ArrayList(helixSelection.Range) = .empty;
        defer ranges.deinit(self.allocator);
        try ranges.ensureTotalCapacity(self.allocator, normalized.len * copies);

        if (above) {
            var edits: ArrayList(PendingEdit) = .empty;
            defer edits.deinit(self.allocator);
            const starts = try self.allocator.alloc(usize, normalized.len);
            defer self.allocator.free(starts);
            const repeated = try self.repeatText(eol, copies);
            defer self.allocator.free(repeated);
            for (normalized, 0..) |selection, index| {
                const position = Position.init(selection.startLineNumber, 1);
                starts[index] = model.getOffsetAt(position);
                try edits.append(self.allocator, .{ .range = Range.fromPositions(position, position), .text = repeated });
            }
            const order = try self.allocator.alloc(usize, normalized.len);
            defer self.allocator.free(order);
            for (order, 0..) |*slot, index| slot.* = index;
            const OrderContext = struct {
                starts: []const usize,
                fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                    if (ctx.starts[a] != ctx.starts[b]) return ctx.starts[a] < ctx.starts[b];
                    return a < b;
                }
            };
            std.mem.sortUnstable(usize, order, OrderContext{ .starts = starts }, OrderContext.lessThan);
            const block_starts = try self.allocator.alloc(usize, normalized.len);
            defer self.allocator.free(block_starts);
            var inserted_before: usize = 0;
            for (order) |index| {
                block_starts[index] = starts[index] + inserted_before;
                inserted_before += repeated.len;
            }
            try self.applyEditBatch(edits.items, .cursor_start);
            for (normalized, 0..) |_, index| {
                for (0..copies) |copy| {
                    const offset = block_starts[index] + copy * eol.len;
                    try ranges.append(self.allocator, helixSelection.Range.point(offset));
                }
            }
        } else {
            const targets = try self.allocator.alloc(Selection, normalized.len);
            defer self.allocator.free(targets);
            for (normalized, 0..) |selection, index| {
                const target = self.lineEndPosition(helixSelection.lineBeforeEnd(selection));
                targets[index] = Selection.init(target.lineNumber, target.column, target.lineNumber, target.column);
            }
            try self.setSelections(targets);
            for (0..copies) |_| try self.editor.newline();
            const opened = try self.editorSelections();
            defer self.allocator.free(opened);
            for (opened) |selection| {
                const cursor = selection.getPosition();
                const first_line = cursor.lineNumber -| (copies - 1);
                for (0..copies) |copy| {
                    const position = Position.init(first_line + copy, cursor.column);
                    const offset = model.getOffsetAt(position);
                    try ranges.append(self.allocator, helixSelection.Range.point(offset));
                }
            }
        }
        // Helix `open` places a point selection on each new line; the insert
        // range is that point's one-grapheme range.
        try self.beginInsertRanges(ranges.items);
        try self.startInsertTracking();
        self.insert_restore_cursor = false;
        self.last_insert_entry = if (above) .open_above else .open_below;
        self.mode = .insert;
        self.insert_group = true;
        self.resetInsertRecording();
        self.resetPending();
    }

    fn finishInsert(self: *HelixEngine) !void {
        self.stopInsertTracking();
        self.editor.cancelEditorSuggestions();
        if (self.insert_buffer.items.len > 0) {
            self.last_insert_text.clearRetainingCapacity();
            try self.last_insert_text.appendSlice(self.allocator, self.insert_buffer.items);
        }
        self.resetInsertRecording();
        self.mode = .normal;
        self.minor_select = false;
        self.resetPending();

        if (self.insert_ranges.items.len > 0) {
            const model = self.editor.model;
            const length = self.modelLength();
            const updated = try self.allocator.alloc(Selection, self.insert_ranges.items.len);
            defer self.allocator.free(updated);
            for (self.insert_ranges.items, 0..) |range, index| {
                const anchor = model.getPositionAt(@min(range.anchor, length));
                var head = model.getPositionAt(@min(range.head, length));
                // Helix `enter_normal_mode`: only append mode (`restore_cursor`)
                // moves the head one grapheme back.
                if (self.insert_restore_cursor and range.head > range.anchor) {
                    head = try helixSelection.prevGraphemePosition(model, head);
                }
                updated[index] = try helixSelection.ensureSelectionInvariants(
                    model,
                    Selection.init(anchor.lineNumber, anchor.column, head.lineNumber, head.column),
                );
            }
            self.insert_ranges.clearRetainingCapacity();
            self.insert_restore_cursor = false;
            // Preserve selection order: index 0 is Helix's primary selection.
            try self.setSelections(updated);
        } else {
            const selections = try self.editorSelections();
            defer self.allocator.free(selections);
            const collapsed = try self.allocator.alloc(Selection, selections.len);
            defer self.allocator.free(collapsed);
            for (selections, 0..) |selection, index| {
                const head = selection.getPosition();
                var column = head.column;
                if (column > 1) column = self.prevColumn(head.lineNumber, column) catch column;
                collapsed[index] = Selection.init(head.lineNumber, column, head.lineNumber, column);
            }
            try self.setNormalizedSelections(collapsed);
        }
        if (self.insert_group) {
            self.endUndoGroup();
            self.insert_group = false;
        }
    }

    /// Keep insert-mode range mapping and insertion recording active for the
    /// whole session. Keys handled outside Helix (inline completion acceptance,
    /// extension/API edits) must not leave `insert_ranges` stale.
    fn startInsertTracking(self: *HelixEngine) !void {
        if (self.insert_content_model != null) return;
        const model = self.editor.model;
        const listener = try model.onDidChangeContentWithContextId(self, recordInsertChanges);
        errdefer model.removeDidChangeContentListener(listener);
        const dispose_listener = try model.listenWillDispose(self, onInsertModelWillDispose);
        self.insert_content_listener = listener;
        self.insert_content_will_dispose = dispose_listener;
        self.insert_content_model = model;
    }

    fn stopInsertTracking(self: *HelixEngine) void {
        if (self.insert_content_model) |model| {
            if (self.insert_content_listener) |listener| model.removeDidChangeContentListener(listener);
            if (self.insert_content_will_dispose) |listener| model.unlistenWillDispose(listener);
        }
        self.insert_content_listener = null;
        self.insert_content_will_dispose = null;
        self.insert_content_model = null;
    }

    fn onInsertModelWillDispose(_: void, self: *HelixEngine) anyerror!void {
        // TextModel fires willDispose before deinit; the emitter unmounts these
        // listeners itself, so only clear references that could become stale.
        self.insert_content_listener = null;
        self.insert_content_will_dispose = null;
        self.insert_content_model = null;
    }

    const InsertInput = union(enum) { key: KeyInputEvent, command: Command };

    fn handleInsert(self: *HelixEngine, input: InsertInput) !bool {
        const model = self.editor.model;
        const offset = model.getOffsetAt(self.editor.cursorPosition());
        const next_segment = InsertSegment{
            .model_start = offset,
            .buffer_start = self.insert_buffer.items.len,
        };
        const segment = self.insert_segment orelse next_segment;
        const length = self.insert_buffer.items.len - segment.buffer_start;
        self.insert_segment = if (offset >= segment.model_start and offset <= segment.model_start + length)
            segment
        else
            next_segment;

        switch (input) {
            .key => |event| return self.dispatchInsertKey(&event),
            .command => |command| {
                try self.dispatchCommand(command);
                return true;
            },
        }
    }

    // Keep the primary insertion in document order, including auto-closed
    // pairs and completion replacements. Edits before it shift the segment
    // without adding text from secondary cursors or completion imports.
    fn recordInsertChanges(event: InternalModelContentChangeEvent, self: *HelixEngine) !void {
        // Map the remembered insert-mode Helix ranges through the edit with
        // the same sticky associations Helix uses.
        if (self.insert_ranges.items.len > 0 and event.contentChangedEvent.changes.items.len > 0) {
            const events = event.contentChangedEvent.changes.items;
            const changes = try self.allocator.alloc(helixSelection.Change, events.len);
            defer self.allocator.free(changes);
            for (events, 0..) |change, index| {
                // The event lists changes from the end of the document to the
                // beginning; `mapOffset` wants ascending document order.
                changes[events.len - 1 - index] = .{
                    .start = change.rangeOffset,
                    .end = change.rangeOffset + change.rangeLength,
                    .inserted_len = change.text.items.len,
                };
            }
            var mapper = try helixSelection.OffsetMapper.init(self.allocator, changes);
            defer mapper.deinit(self.allocator);
            for (self.insert_ranges.items) |*range| {
                range.* = mapper.mapRange(range.*);
            }
        }

        var segment = self.insert_segment orelse return;
        defer self.insert_segment = segment;
        for (event.contentChangedEvent.changes.items) |change| {
            const start = change.rangeOffset;
            const end = start + change.rangeLength;
            const text = change.text.items;
            if (end < segment.model_start) {
                segment.model_start = segment.model_start - change.rangeLength + text.len;
                continue;
            }
            const length = self.insert_buffer.items.len - segment.buffer_start;
            if (start > segment.model_start + length) continue;
            const first = start -| segment.model_start;
            const last = @min(end -| segment.model_start, length);
            try self.insert_buffer.replaceRange(self.allocator, segment.buffer_start + first, last - first, text);
            segment.model_start = @min(segment.model_start, start);
        }
    }

    fn resetInsertRecording(self: *HelixEngine) void {
        self.insert_buffer.clearRetainingCapacity();
        self.insert_segment = null;
    }

    fn dispatchInsertKey(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        if (self.pending_insert_register) {
            self.pending_insert_register = false;
            switch (event.key) {
                .char => |char| {
                    if (char <= 0xFF) try self.insertRegisterAt(@intCast(char));
                    return true;
                },
                .text => |text| {
                    if (text.len > 0) try self.insertRegisterAt(text[0]);
                    return true;
                },
                else => return true,
            }
        }
        switch (event.key) {
            .char => |char| {
                if (event.mods.ctrl and char != ' ' and char != '@') return self.handleInsertCtrl(char);
                if (event.mods.alt) return self.handleInsertAlt(char);
            },
            .escape => {
                try self.dispatchCommand(.normal_mode);
                return true;
            },
            .tab => {
                try self.dispatchCommand(.smart_tab);
                return true;
            },
            .backtab => {
                self.editor.dispatchEditorKeyWithFallback(event, .{ .key = .{ .text = "\t" } });
                return true;
            },
            .home => {
                try self.insertGotoLineStart();
                try self.syncInsertRangesToCursor();
                return true;
            },
            .backspace => if (event.mods.alt) {
                try self.dispatchCommand(.delete_word_backward);
                return true;
            },
            .delete => if (event.mods.alt) {
                try self.dispatchCommand(.delete_word_forward);
                return true;
            },
            .insert, .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .paste_start, .paste_end => return false,
            else => {},
        }
        self.editor.dispatchEditorKey(event);
        switch (event.key) {
            .left, .right, .up, .down, .end, .page_up, .page_down => try self.syncInsertRangesToCursor(),
            else => {},
        }
        return true;
    }

    fn handleInsertCtrl(self: *HelixEngine, char: u21) !bool {
        switch (char) {
            'w' => try self.dispatchCommand(.delete_word_backward),
            'u' => try self.dispatchCommand(.kill_to_line_start),
            'k' => try self.dispatchCommand(.kill_to_line_end),
            'r' => try self.dispatchCommand(.insert_register),
            's' => try self.dispatchCommand(.commit_undo_checkpoint),
            'd' => try self.dispatchCommand(.delete_char_forward),
            'h' => try self.dispatchCommand(.delete_char_backward),
            'j' => try self.dispatchCommand(.insert_newline),
            'c' => try self.finishInsert(),
            'x' => try self.dispatchCommand(.completion),
            else => return false,
        }
        return true;
    }

    fn handleInsertAlt(self: *HelixEngine, char: u21) !bool {
        switch (char) {
            'd' => try self.dispatchCommand(.delete_word_forward),
            '`' => {},
            else => return false,
        }
        return true;
    }

    fn insertTab(self: *HelixEngine) !void {
        const options = self.editor.model.getOptions();
        if (!options.insertSpaces) return self.editor.insertText("\t");
        const spaces = try self.allocator.alloc(u8, options.indentSize);
        defer self.allocator.free(spaces);
        @memset(spaces, ' ');
        try self.editor.insertText(spaces);
    }

    fn commitUndoCheckpoint(self: *HelixEngine) !void {
        if (!self.insert_group) return;
        self.endUndoGroup();
        self.beginUndoGroup();
    }

    /// Helix insert-mode Home (`goto_line_start`): move every insertion point
    /// to column 1 rather than the editor's smart-home column.
    fn insertGotoLineStart(self: *HelixEngine) !void {
        const selections = try self.editor.getSelections(self.allocator);
        defer self.allocator.free(selections);
        const points = try self.allocator.alloc(Selection, selections.len);
        defer self.allocator.free(points);
        for (selections, 0..) |selection, index| {
            const line = selection.getPosition().lineNumber;
            points[index] = Selection.init(line, 1, line, 1);
        }
        try self.editor.setSelections(points);
    }

    /// Cursor movement in insert mode changes the selection, so the remembered
    /// insert ranges must follow the editor point before Escape collapses them.
    fn syncInsertRangesToCursor(self: *HelixEngine) !void {
        const selections = try self.editor.getSelections(self.allocator);
        defer self.allocator.free(selections);
        self.insert_ranges.clearRetainingCapacity();
        try self.insert_ranges.ensureTotalCapacity(self.allocator, selections.len);
        for (selections) |selection| {
            const position = selection.getPosition();
            self.insert_ranges.appendAssumeCapacity(helixSelection.Range.point(self.editor.model.getOffsetAt(position)));
        }
    }

    /// Helix `smart_tab`: when every cursor follows only whitespace on its
    /// line insert a literal tab. Otherwise move to the snippet or node end.
    fn smartTab(self: *HelixEngine) !void {
        // The completion menu consumes Tab before Helix's keymap does.
        if (self.editor.editorSuggestionsOpen()) {
            self.editor.dispatchEditorKey(&.{ .key = .tab });
            return;
        }
        const selections = try self.editor.getSelections(self.allocator);
        defer self.allocator.free(selections);
        var whitespace = selections.len > 0;
        for (selections) |selection| {
            const position = selection.getPosition();
            const line = self.editor.model.getLineContent(position.lineNumber) catch {
                whitespace = false;
                break;
            };
            defer line.deinit();
            const end = @min(position.column - 1, line.items.len);
            for (line.items[0..end]) |byte| {
                if (byte != ' ' and byte != '\t') {
                    whitespace = false;
                    break;
                }
            }
            if (!whitespace) break;
        }
        if (whitespace) return self.editor.insertText("\t");
        if (self.editor.inSnippet()) {
            _ = try self.commands.execute("jumpToNextSnippetPlaceholder");
            return self.syncInsertRangesToCursor();
        }
        try self.structural(.{ .action = .end });
    }

    fn deleteWordBefore(self: *HelixEngine) !void {
        const model = self.editor.model;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var cursor = LineCursor.init(model);
        defer cursor.deinit();
        for (normalized) |selection| {
            const head = try helixSelection.cursorPosition(model, selection);
            const moved = try wordMovePosition(&cursor, Selection.init(head.lineNumber, head.column, head.lineNumber, head.column), 1, .prev_start, .regular);
            const target = moved.getStartPosition();
            if (target.equals(head)) continue;
            try edits.append(self.allocator, .{ .range = Range.fromPositions(target, head), .text = "" });
        }
        if (edits.items.len == 0) return;
        try self.applyEditBatch(edits.items, .cursor_start);
    }

    fn deleteWordForward(self: *HelixEngine) !void {
        const model = self.editor.model;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var cursor = LineCursor.init(model);
        defer cursor.deinit();
        for (normalized) |selection| {
            const head = try helixSelection.cursorPosition(model, selection);
            const moved = try wordMovePosition(&cursor, Selection.init(head.lineNumber, head.column, head.lineNumber, head.column), 1, .next_end, .regular);
            const target = moved.getEndPosition();
            if (target.equals(head)) continue;
            try edits.append(self.allocator, .{ .range = Range.fromPositions(head, target), .text = "" });
        }
        if (edits.items.len == 0) return;
        try self.applyEditBatch(edits.items, .cursor_start);
    }

    fn deleteToLineStart(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        for (normalized) |selection| {
            const head = self.selectionCursor(selection);
            const start = Position.init(head.lineNumber, 1);
            if (start.equals(head)) continue;
            try edits.append(self.allocator, .{ .range = Range.fromPositions(start, head), .text = "" });
        }
        if (edits.items.len == 0) return;
        try self.applyEditBatch(edits.items, .cursor_start);
    }

    fn deleteToLineEnd(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        for (normalized) |selection| {
            const head = self.selectionCursor(selection);
            const end = self.lineEndPosition(head.lineNumber);
            if (end.equals(head)) continue;
            try edits.append(self.allocator, .{ .range = Range.fromPositions(head, end), .text = "" });
        }
        if (edits.items.len == 0) return;
        try self.applyEditBatch(edits.items, .cursor_start);
    }

    fn insertRegisterAt(self: *HelixEngine, name: u8) !void {
        var loaded = (try self.readRegister(name)) orelse return;
        defer loaded.deinit(self.allocator);
        const register = &loaded;
        if (register.entries.items.len == 0) return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        for (register.entries.items, 0..) |entry, index| {
            if (index > 0) try text.append(self.allocator, '\n');
            try text.appendSlice(self.allocator, entry.text);
        }
        try self.editor.insertText(text.items);
    }

    fn repeatInsert(self: *HelixEngine, count: usize) !void {
        const entry = self.last_insert_entry orelse return;
        const raw_text = self.last_insert_text.items;
        const eol: []const u8 = if (self.editor.model.getEOL() == .CRLF) "\r\n" else "\n";
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        if (entry != .open_above and entry != .open_below) {
            var remaining = @max(count, 1);
            while (remaining > 0) : (remaining -= 1) try text.appendSlice(self.allocator, raw_text);
        }

        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var above_buffer: std.ArrayList(u8) = .empty;
        defer above_buffer.deinit(self.allocator);
        var below_buffer: std.ArrayList(u8) = .empty;
        defer below_buffer.deinit(self.allocator);
        if (entry == .open_above) {
            try above_buffer.appendSlice(self.allocator, raw_text);
            try above_buffer.appendSlice(self.allocator, eol);
        } else if (entry == .open_below) {
            try below_buffer.appendSlice(self.allocator, eol);
            try below_buffer.appendSlice(self.allocator, raw_text);
        }
        switch (entry) {
            .insert, .append => {
                var changes: std.ArrayList(helixSelection.Change) = .empty;
                defer changes.deinit(self.allocator);
                const expanded = try self.allocator.alloc(helixSelection.Range, normalized.len);
                defer self.allocator.free(expanded);
                for (normalized, 0..) |selection, index| {
                    const range = self.selectionRange(selection);
                    // insert_mode reverses the range before typing. Repeating
                    // the edit must preserve that direction through the change.
                    expanded[index] = if (entry == .insert)
                        .{ .anchor = range.upper(), .head = range.from() }
                    else
                        range;
                    const cursor = if (entry == .insert) selection.getStartPosition() else self.selectionCursor(selection);
                    const offset = self.editor.model.getOffsetAt(cursor);
                    try edits.append(self.allocator, .{ .range = Range.fromPositions(cursor, cursor), .text = text.items });
                    try changes.append(self.allocator, .{ .start = offset, .end = offset, .inserted_len = text.items.len });
                }
                if (edits.items.len == 0) return;
                self.beginUndoGroup();
                defer self.endUndoGroup();
                try self.applyEditBatch(edits.items, .cursor_end);
                std.mem.sortUnstable(helixSelection.Change, changes.items, {}, helixSelection.Change.lessThan);
                var mapper = try helixSelection.OffsetMapper.init(self.allocator, changes.items);
                defer mapper.deinit(self.allocator);
                const mapped = try self.allocator.alloc(Selection, normalized.len);
                defer self.allocator.free(mapped);
                for (expanded, 0..) |range_value, index| {
                    mapped[index] = self.selectionFromRange(mapper.mapRange(range_value));
                }
                try self.setMovedSelections(mapped);
                return;
            },
            .line_start => {
                // Each repeated insert-at-line-start moves the cursor back to
                // the line's first non-blank before typing again.
                const copies = @max(count, 1);
                self.beginUndoGroup();
                defer self.endUndoGroup();
                for (0..copies) |_| {
                    const current = try self.getSelections();
                    defer self.allocator.free(current);
                    const current_normalized = try self.normalizeSelections(current);
                    defer self.allocator.free(current_normalized);
                    var iter_edits: ArrayList(PendingEdit) = .empty;
                    defer iter_edits.deinit(self.allocator);
                    for (current_normalized) |selection| {
                        const line = self.selectionCursor(selection).lineNumber;
                        const position = self.firstNonBlank(line);
                        try iter_edits.append(self.allocator, .{ .range = Range.fromPositions(position, position), .text = raw_text });
                    }
                    if (iter_edits.items.len == 0) return;
                    try self.applyEditBatch(iter_edits.items, .cursor_end);
                }
                return;
            },
            .line_end => for (normalized) |selection| {
                const line = self.selectionCursor(selection).lineNumber;
                const position = self.lineEndPosition(line);
                try edits.append(self.allocator, .{ .range = Range.fromPositions(position, position), .text = text.items });
            },
            .open_below => {
                const repeated = try self.repeatText(below_buffer.items, count);
                defer self.allocator.free(repeated);
                for (normalized) |selection| {
                    const position = self.lineEndPosition(helixSelection.lineBeforeEnd(selection));
                    try edits.append(self.allocator, .{ .range = Range.fromPositions(position, position), .text = repeated });
                }
                if (edits.items.len == 0) return;
                self.beginUndoGroup();
                defer self.endUndoGroup();
                try self.applyEditBatch(edits.items, .cursor_end);
                return;
            },
            .open_above => {
                const repeated = try self.repeatText(above_buffer.items, count);
                defer self.allocator.free(repeated);
                const model = self.editor.model;
                const starts = try self.allocator.alloc(usize, normalized.len);
                defer self.allocator.free(starts);
                for (normalized, 0..) |selection, index| {
                    const position = Position.init(selection.startLineNumber, 1);
                    starts[index] = model.getOffsetAt(position);
                    try edits.append(self.allocator, .{ .range = Range.fromPositions(position, position), .text = repeated });
                }
                if (edits.items.len == 0) return;
                const order = try self.allocator.alloc(usize, normalized.len);
                defer self.allocator.free(order);
                for (order, 0..) |*slot, index| slot.* = index;
                const OrderContext = struct {
                    starts: []const usize,
                    fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                        if (ctx.starts[a] != ctx.starts[b]) return ctx.starts[a] < ctx.starts[b];
                        return a < b;
                    }
                };
                std.mem.sortUnstable(usize, order, OrderContext{ .starts = starts }, OrderContext.lessThan);
                const block_starts = try self.allocator.alloc(usize, normalized.len);
                defer self.allocator.free(block_starts);
                var inserted_before: usize = 0;
                for (order) |index| {
                    block_starts[index] = starts[index] + inserted_before;
                    inserted_before += repeated.len;
                }
                self.beginUndoGroup();
                defer self.endUndoGroup();
                try self.applyEditBatch(edits.items, .cursor_start);
                const first_line_len = std.mem.indexOfAny(u8, raw_text, "\r\n") orelse raw_text.len;
                const length = self.modelLength();
                const updated = try self.allocator.alloc(Selection, normalized.len);
                defer self.allocator.free(updated);
                for (normalized, 0..) |_, index| {
                    const anchor_offset = @min(block_starts[index] + first_line_len, length);
                    const head_offset = @min(anchor_offset + eol.len, length);
                    const anchor = model.getPositionAt(anchor_offset);
                    const head = model.getPositionAt(head_offset);
                    updated[index] = Selection.init(anchor.lineNumber, anchor.column, head.lineNumber, head.column);
                }
                try self.setMovedSelections(updated);
                return;
            },
            .change => {
                // Change replay deletes each current selection and types the
                // recorded text again, so every iteration operates on the
                // selection left by the previous one.
                const copies = @max(count, 1);
                self.beginUndoGroup();
                defer self.endUndoGroup();
                for (0..copies) |_| {
                    const current = try self.getSelections();
                    defer self.allocator.free(current);
                    const current_normalized = try self.normalizeSelections(current);
                    defer self.allocator.free(current_normalized);
                    var iter_edits: ArrayList(PendingEdit) = .empty;
                    defer iter_edits.deinit(self.allocator);
                    for (current_normalized) |selection| {
                        const range = try self.effectiveRange(selection);
                        try iter_edits.append(self.allocator, .{ .range = range, .text = raw_text });
                    }
                    if (iter_edits.items.len == 0) return;
                    try self.applyEditBatch(iter_edits.items, .cursor_end);
                }
                return;
            },
        }
        if (edits.items.len == 0) return;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .cursor_end);
    }

    // ------------------------------------------------------------------
    // Macros
    // ------------------------------------------------------------------

    // Keep the default @ macro independent of the named a-z macros.
    fn takeMacroIndex(self: *HelixEngine) usize {
        const name = self.takeRegister();
        return if (name >= 'a' and name <= 'z') name - 'a' else 26;
    }

    fn toggleMacroRecording(self: *HelixEngine) !void {
        if (self.macro_recording) |_| {
            self.macro_recording = null;
            return;
        }
        const index = self.takeMacroIndex();
        if (self.macros[index]) |*list| {
            clearMacroSteps(self.allocator, list);
        } else {
            self.macros[index] = .empty;
        }
        self.macro_recording = index;
    }

    fn replayMacro(self: *HelixEngine, count: usize) anyerror!void {
        const index = self.takeMacroIndex();
        const list = self.macros[index] orelse return;
        if (self.macro_active[index]) {
            self.window.setMessage("Helix: macro already playing");
            return;
        }
        self.macro_active[index] = true;
        defer self.macro_active[index] = false;
        const was_replaying = self.replaying;
        self.replaying = true;
        defer self.replaying = was_replaying;
        var remaining = @max(count, 1);
        replay: while (remaining > 0) : (remaining -= 1) {
            for (list.items) |recorded| {
                const count_digit = switch (recorded) {
                    .event => |event| blk: {
                        const digit = isCountDigitEvent(&event, self.count_active);
                        _ = try self.dispatchKey(&event);
                        break :blk digit;
                    },
                    .command => |command| blk: {
                        try self.dispatchNamedCommand(command);
                        break :blk false;
                    },
                };
                // A recorded close command destroys the editor mid-macro; the
                // outer handleKey owns the post-key reconciliation, so no
                // later recorded key may run against the freed editor.
                if (self.editor_closed) break :replay;
                try self.finishCommand(count_digit);
            }
        }
    }

    fn recordMacroKey(self: *HelixEngine, event: *const KeyInputEvent) !void {
        const index = self.macro_recording orelse return;
        if (self.macros[index] == null) self.macros[index] = .empty;
        var recorded = KeyInputEvent{ .key = event.key, .mods = event.mods };
        if (event.key == .text) recorded.key = .{ .text = try self.allocator.dupe(u8, event.key.text) };
        errdefer if (recorded.key == .text) self.allocator.free(recorded.key.text);
        try self.macros[index].?.append(self.allocator, .{ .event = recorded });
    }

    // ------------------------------------------------------------------
    // Search
    // ------------------------------------------------------------------

    fn matchCase(self: *HelixEngine, pattern: []const u8) bool {
        return switch (self.case_mode) {
            .sensitive => true,
            .ignore => false,
            .smart => containsUppercase(pattern),
        };
    }

    /// Helix search_selection_impl sets the search pattern without moving.
    /// Both * and Alt-* escape literal text. Only * adds word boundaries.
    fn searchSelection(self: *HelixEngine, word_boundary: bool) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len == 0) return;

        // A bare editor point has no Helix block selection. Keep the editor's
        // word-under-cursor behavior for that entry path.
        if (selections.len == 1 and selections[0].isEmpty()) {
            const head = selections[0].getPosition();
            const content = try self.editor.model.getLineContent(head.lineNumber);
            defer content.deinit();
            const column = head.column - 1;
            const current = wordClassAt(content.items, column);
            if (current == 0) return;
            var start = column;
            while (start > 0 and wordClassAt(content.items, start - 1) == current) start -= 1;
            var end = column;
            while (end < content.items.len and wordClassAt(content.items, end) == current) end += 1;
            selections[0] = Selection.init(head.lineNumber, start + 1, head.lineNumber, end + 1);
            try self.setSelections(selections);
        }

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var pattern: std.ArrayList(u8) = .empty;
        var reader = try TextReader.init(self.editor.model);
        defer reader.deinit();
        for (selections) |selection| {
            const range = self.selectionRange(selection);
            if (range.isEmpty()) continue;
            const text = try self.editor.model.getValueInRange(Range.fromPositions(selection.getStartPosition(), selection.getEndPosition()), .LF);
            defer text.deinit();
            var part: std.ArrayList(u8) = .empty;
            if (word_boundary and isWordByte(text.items[0]) and
                (range.from() == 0 or !isWordByte(try reader.byteAt(range.from() - 1))))
            {
                try part.appendSlice(allocator, "\\b");
            }
            try appendRegexEscaped(allocator, &part, text.items);
            if (word_boundary and isWordByte(text.items[text.items.len - 1]) and
                range.upper() < reader.len and !isWordByte(try reader.byteAt(range.upper())))
            {
                try part.appendSlice(allocator, "\\b");
            }
            if ((try seen.getOrPut(allocator, part.items)).found_existing) continue;
            if (pattern.items.len > 0) try pattern.append(allocator, '|');
            try pattern.appendSlice(allocator, part.items);
        }
        self.last_search.clearRetainingCapacity();
        try self.last_search.appendSlice(self.allocator, pattern.items);
        self.search_is_regex = true;
    }

    fn searchAgain(self: *HelixEngine, count: usize, forward: bool, extend: bool) !void {
        const pattern = self.last_search.items;
        if (pattern.len == 0) return;
        for (0..@max(count, 1)) |_| {
            _ = try self.searchFrom(self.selections.items, pattern, forward, extend) orelse break;
        }
    }

    /// Helix search_impl starts at the primary range's exclusive end or
    /// ordered start. The model matcher already wraps around the document.
    fn searchFrom(self: *HelixEngine, origin: []const Selection, pattern: []const u8, forward: bool, extend: bool) !?Range {
        if (origin.len == 0) return null;
        const primary = origin[0];
        const model = self.editor.model;
        const match_case = self.matchCase(pattern);
        const match = if (forward)
            try model.findNextMatch(pattern, primary.getEndPosition(), self.search_is_regex, match_case, null, false)
        else
            try model.findPreviousMatch(pattern, primary.getStartPosition(), self.search_is_regex, match_case, null, false);
        const range = (match orelse return null).range;
        if (range.endLineNumber == 1 and range.endColumn == 1) return null;

        // Replace just the primary range or push a new primary in Select
        // mode. Each counted step must see the preceding selection change.
        const others = if (extend) origin else origin[1..];
        const updated = try self.allocator.alloc(Selection, others.len + 1);
        defer self.allocator.free(updated);
        updated[0] = if (primary.getDirection() == .RTL)
            Selection.fromPositions(range.endPosition(), range.startPosition())
        else
            Selection.fromPositions(range.startPosition(), range.endPosition());
        @memcpy(updated[1..], others);
        try self.setNormalizedSelections(updated);
        self.editor.revealRange(range);
        return range;
    }

    fn regexSelection(self: *HelixEngine, search_data: SearchData, split: bool, validate: bool) !void {
        const model = self.editor.model;
        const normalized = try self.normalizeSelections(self.selections.items);
        defer self.allocator.free(normalized);
        var result: std.ArrayList(Selection) = .empty;
        defer result.deinit(self.allocator);
        const cap: usize = 10000;
        for (normalized) |selection| {
            if (result.items.len >= cap) break;
            const selection_start = selection.getStartPosition();
            const selection_end = selection.getEndPosition();
            const scope_range = Range.fromPositions(selection_start, selection_end);
            const remaining = cap - result.items.len;
            var matches = try text_model_search.TextModelSearch.findMatchesWithData(model, search_data, scope_range, false, remaining);
            defer FindMatch.freeList(&matches, model.getAllocator());

            if (!split) {
                try result.ensureUnusedCapacity(self.allocator, matches.items.len);
                for (matches.items) |found_match| {
                    // A zero-width anchor at the exclusive end is outside the selection.
                    if (found_match.range.startPosition().equals(selection_end)) continue;
                    result.appendAssumeCapacity(Selection.init(
                        found_match.range.startLineNumber,
                        found_match.range.startColumn,
                        found_match.range.endLineNumber,
                        found_match.range.endColumn,
                    ));
                }
            } else {
                // Helix split_on_matches keeps leading and interior empty
                // ranges, but excludes a trailing empty range.
                var piece_pos = selection_start;
                for (matches.items) |found_match| {
                    try result.append(self.allocator, Selection.fromPositions(piece_pos, found_match.range.startPosition()));
                    if (result.items.len >= cap) break;
                    piece_pos = found_match.range.endPosition();
                }
                if (result.items.len < cap and (selection.isEmpty() or Position.compare(piece_pos, selection_end) < 0)) {
                    try result.append(self.allocator, Selection.fromPositions(piece_pos, selection_end));
                }
            }
        }

        if (result.items.len == 0) {
            if (validate) self.window.setMessage("Helix: no matches");
            return;
        }
        try self.setMovedSelections(result.items);
    }

    // ------------------------------------------------------------------
    // Prompts and command line
    // ------------------------------------------------------------------

    pub fn hasPrompt(self: *const HelixEngine) bool {
        return self.mode == .command_line or self.prompt_origin != null;
    }

    fn beginPrompt(self: *HelixEngine, mode: Mode) !void {
        if (mode != .command_line) {
            self.prompt_origin = .{ .selections = try self.getSelections(), .top = self.editor.topViewLine() };
        }
        self.command_line.begin();
        if (self.prompt_origin != null) {
            self.command_line.input.callback_context = self;
            self.command_line.input.on_change = onPatternChanged;
        }
        self.prompt_select = self.extendMode();
        self.mode = mode;
    }

    fn freePromptOrigin(self: *HelixEngine) void {
        if (self.prompt_origin) |origin| self.allocator.free(origin.selections);
        self.prompt_origin = null;
    }

    /// Detach without calling into a possibly closed editor.
    pub fn finishPrompt(self: *HelixEngine) void {
        if (!self.hasPrompt()) return;
        self.shell_prompt = null;
        self.command_line.input.focused = false;
        self.command_line.input.on_change = null;
        self.freePromptOrigin();
        self.mode = if (self.prompt_select) .select else .normal;
        self.prompt_select = false;
        self.minor_select = false;
        self.count = 0;
        self.count_active = false;
    }

    fn cancelPrompt(self: *HelixEngine) !void {
        defer self.finishPrompt();
        if (self.prompt_origin != null) try self.restorePromptOrigin();
    }

    fn restorePromptOrigin(self: *HelixEngine) !void {
        const origin = self.prompt_origin.?;
        try self.setSelections(origin.selections);
        _ = self.editor.setTopViewLine(origin.top);
    }

    fn runShell(self: *HelixEngine, command: Command, input: []const u8) !void {
        if (input.len == 0) return;
        const io = self.window.io orelse return self.structureMessage("Helix: shell unavailable");
        const shell = @import("helixShell.zig");
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const sels = try self.normalizeSelections(self.selections.items);
        defer self.allocator.free(sels);
        // Processes see selections in document order. Keep the primary first
        // in the edit array, as required by applyEditBatch.
        var edits = try a.alloc(PendingEdit, sels.len);
        var kept: std.ArrayList(Selection) = .empty;
        const primary = sels[0].documentIndex(sels);
        const pipe = command == .shell_pipe or command == .shell_pipe_to or command == .shell_keep_pipe;
        var shared: ?[]const u8 = null;
        const cwd = if (self.window.working_directory_fn) |root| root(self.window.context) else null;
        var next_primary: ?usize = null;
        for (0..sels.len) |i| {
            const index = if (i == primary) 0 else if (i < primary) i + 1 else i;
            const sel = sels[index];
            const range = try self.effectiveRange(sel);
            const text = try self.rangeText(range);
            defer self.allocator.free(text);
            const output = shared orelse blk: {
                const result = try shell.run(a, io, cwd, input, if (pipe) text else null);
                if (command == .shell_keep_pipe) {
                    if (result.term.success()) {
                        if (i >= primary and next_primary == null) next_primary = kept.items.len;
                        try kept.append(a, sel);
                    }
                    continue;
                }
                if (!result.term.success()) return self.structureMessage("Helix: shell command failed");
                if (command == .shell_pipe_to) continue;
                var bytes: []const u8 = if (result.stderr.len > 0) result.stderr else result.stdout;
                if (!std.unicode.utf8ValidateSlice(bytes)) return self.structureMessage("Helix: shell output is not UTF-8");
                if (!std.mem.endsWith(u8, text, "\n") and std.mem.endsWith(u8, bytes, "\n")) {
                    bytes = bytes[0 .. bytes.len - 1];
                    if (std.mem.endsWith(u8, bytes, "\r")) bytes = bytes[0 .. bytes.len - 1];
                }
                if (!pipe) shared = bytes;
                break :blk bytes;
            };
            edits[index] = .{ .range = switch (command) {
                .shell_insert_output => range.collapseToStart(),
                .shell_append_output => range.collapseToEnd(),
                else => range,
            }, .text = output, .reverse_selection = sel.getDirection() == .RTL };
        }
        if (command == .shell_keep_pipe) {
            if (kept.items.len == 0) return self.structureMessage("Helix: no selections remaining");
            const first = next_primary orelse kept.items.len - 1;
            try self.setSelections(try self.normalizeInPlaceWithPrimary(kept.items, kept.items[first]));
        } else if (command != .shell_pipe_to) {
            try self.applyEditBatch(edits, .inserted_range);
        }
    }

    fn handlePrompt(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        switch (self.command_line.handleKey(event, .helix)) {
            .editing => {},
            .cancel => try self.cancelPrompt(),
            .accept => if (self.mode == .command_line) {
                // An Ex command can close this editor or switch panes.
                const shell = self.shell_prompt;
                self.finishPrompt();
                if (shell) |command| {
                    self.runShell(command, self.command_line.input.getValue()) catch self.structureMessage("Helix: shell command failed");
                    return true;
                }
                try self.executeCommandLine();
            } else {
                defer self.finishPrompt();
                try self.updatePattern(self.command_line.input.getValue(), true);
            },
        }
        return true;
    }

    fn onPatternChanged(context: ?*anyopaque, pattern: []const u8) void {
        const self: *HelixEngine = @ptrCast(@alignCast(context.?));
        self.updatePattern(pattern, false) catch |err| self.window.setMessage(@errorName(err));
    }

    /// Helix PromptEvent::Update and Validate share a snapshot. Moving the
    /// input caret alone does not emit a change or repeat a search.
    fn updatePattern(self: *HelixEngine, input: []const u8, validate: bool) !void {
        const search = self.mode == .search_forward or self.mode == .search_backward;
        const pattern = if (search and validate and input.len == 0) self.last_search.items else input;
        if (pattern.len == 0) return self.restorePromptOrigin();

        const origin = self.prompt_origin.?;
        try self.setSelections(origin.selections);
        // Helix's search_impl only moves the selection to the match; it does
        // not push any occurrence-highlight decorations.
        if (search and !validate) {
            _ = try self.searchFrom(origin.selections, pattern, self.mode == .search_forward, self.prompt_select) orelse {
                _ = self.editor.setTopViewLine(origin.top);
                return;
            };
            return;
        }

        var params = text_model_search.SearchParams.init(pattern, !search or self.search_is_regex, self.matchCase(pattern), null);
        const data = try params.parseSearchRequest(self.editor.model.getAllocator()) orelse {
            _ = self.editor.setTopViewLine(origin.top);
            if (validate) self.window.setMessage("invalid regex");
            return;
        };
        defer data.regex.deinit();
        if (validate) self.recordJump();
        switch (self.mode) {
            .search_forward, .search_backward => {
                if (input.len > 0) {
                    try self.last_search.replaceRange(self.allocator, 0, self.last_search.items.len, input);
                }
                _ = try self.searchFrom(origin.selections, pattern, self.mode == .search_forward, self.prompt_select);
            },
            .select_regex, .split_regex => try self.regexSelection(data, self.mode == .split_regex, validate),
            .keep_selections, .remove_selections => try self.applySelectionFilter(data, self.mode == .remove_selections, validate),
            else => unreachable,
        }
    }

    /// Helix `keep_or_remove_matches`: keep or drop each selection whose
    /// fragment matches the regex.
    fn applySelectionFilter(self: *HelixEngine, search_data: SearchData, remove: bool, validate: bool) !void {
        const model = self.editor.model;
        const selections = self.selections.items;
        var result: std.ArrayList(Selection) = .empty;
        defer result.deinit(self.allocator);
        try result.ensureTotalCapacity(self.allocator, selections.len);
        for (selections) |selection| {
            const range = Range.init(
                selection.startLineNumber,
                selection.startColumn,
                selection.endLineNumber,
                selection.endColumn,
            );
            var matches = try text_model_search.TextModelSearch.findMatchesWithData(model, search_data, range, false, 1);
            defer FindMatch.freeList(&matches, model.getAllocator());
            const matched = matches.items.len > 0;
            if (matched != remove) result.appendAssumeCapacity(selection);
        }
        if (result.items.len == 0) {
            if (validate) self.window.setMessage("no selections remaining");
            return;
        }
        try self.setMovedSelections(result.items);
    }

    fn handleSurroundInput(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        switch (event.key) {
            .escape => {
                self.surround = null;
                self.finishMinor();
                return true;
            },
            .char => |char| {
                if (char > 0xFF) return true;
                try self.surroundChar(@intCast(char));
                return true;
            },
            .text => |text| {
                if (text.len > 0) try self.surroundChar(text[0]);
                return true;
            },
            else => return true,
        }
    }

    fn surroundChar(self: *HelixEngine, char: u8) !void {
        var state = self.surround orelse {
            self.finishMinor();
            return;
        };
        switch (state.kind) {
            .add, .delete => {
                self.surround = null;
                try self.applySurround(state.kind, char, 0, state.count);
                self.finishMinor();
            },
            .replace => {
                if (state.stage == 0) {
                    state.first = char;
                    state.stage = 1;
                    self.surround = state;
                } else {
                    self.surround = null;
                    try self.applySurround(.replace, state.first orelse char, char, state.count);
                    self.finishMinor();
                }
            },
        }
    }

    /// Closes the active view/split, matching Helix's `:q`/`:wq`/`:x`. The
    /// host closes every editor in the active group and exits when that closes
    /// the last file.
    fn closeActiveGroup(self: *HelixEngine) !void {
        try self.window.closeActiveGroup();
        self.editor_closed = true;
    }

    fn executeCommandLine(self: *HelixEngine) !void {
        const command = std.mem.trim(u8, self.command_line.input.getValue(), " \t");
        if (command.len == 0) return;
        switch (try CommandLine.executeWorkbench(command, .helix, self.window, self.commands)) {
            .closed => {
                self.editor_closed = true;
                return;
            },
            .handled => return,
            .unhandled => {},
        }
        if (std.mem.eql(u8, command, "w")) {
            _ = try self.commands.execute("workbench.action.files.save");
        } else if (std.mem.eql(u8, command, "wq") or std.mem.eql(u8, command, "x")) {
            try CommandLine.saveAndClose(self.allocator, .helix, self.window, self.commands);
            self.editor_closed = true;
        } else if (std.mem.eql(u8, command, "reload")) {
            _ = try self.commands.execute("workbench.action.files.revert");
        } else if (std.mem.eql(u8, command, "format")) {
            _ = try self.commands.execute("editor.action.formatDocument");
        } else if (std.mem.eql(u8, command, "noh")) {
            self.last_search.clearRetainingCapacity();
        } else if (std.mem.eql(u8, command, "$")) {
            try self.gotoPosition(self.firstNonBlank(self.editor.model.getLineCount()), self.extendMode());
        } else if (std.mem.eql(u8, command, "set ignorecase")) {
            self.case_mode = .ignore;
        } else if (std.mem.eql(u8, command, "set noignorecase")) {
            self.case_mode = .sensitive;
        } else if (std.mem.eql(u8, command, "set smartcase")) {
            self.case_mode = .smart;
        } else if (std.mem.eql(u8, command, "set regex")) {
            self.search_is_regex = true;
        } else if (std.mem.eql(u8, command, "set noregex")) {
            self.search_is_regex = false;
        } else if (std.fmt.parseInt(usize, command, 10)) |line| {
            try self.gotoPosition(self.firstNonBlank(@min(line, self.editor.model.getLineCount())), self.extendMode());
        } else |_| {
            self.window.setMessage("Helix: unsupported command");
        }
    }

    // ------------------------------------------------------------------
    // Minor modes
    // ------------------------------------------------------------------

    pub fn cancelKeymap(self: *HelixEngine) void {
        switch (self.mode) {
            .space_mode, .window_mode, .goto_mode, .match_mode, .view_mode, .left_bracket_mode, .right_bracket_mode => self.finishMinor(),
            .surround_add, .surround_delete, .surround_replace => {
                self.surround = null;
                self.finishMinor();
            },
            else => {},
        }
    }

    fn finishMinor(self: *HelixEngine) void {
        self.mode = if (self.minor_select) .select else .normal;
        self.minor_select = false;
        self.sticky_view = false;
        self.pending_text_object = null;
        self.count = 0;
        self.count_active = false;
    }

    /// Whether the current key opened a prefix, prompt or pending argument
    /// that still needs another key. Counts stay alive across these keys.
    pub fn isCommandPrefix(self: *const HelixEngine) bool {
        switch (self.mode) {
            .goto_mode,
            .match_mode,
            .view_mode,
            .window_mode,
            .space_mode,
            .left_bracket_mode,
            .right_bracket_mode,
            .command_line,
            .search_forward,
            .search_backward,
            .select_regex,
            .split_regex,
            .keep_selections,
            .remove_selections,
            .surround_add,
            .surround_delete,
            .surround_replace,
            => return true,
            else => {},
        }
        return self.register_copy != .idle or self.waiting_register or
            self.pending_find != null or
            self.pending_replace or
            self.pending_insert_register or
            self.pending_text_object != null or
            self.surround != null or
            self.selected_register != null;
    }

    fn handleGotoKey(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        switch (event.key) {
            .escape => self.finishMinor(),
            .char => |char| try self.handleGotoChar(char),
            .text => |text| {
                var view = std.unicode.Utf8View.init(text) catch return true;
                var iterator = view.iterator();
                if (iterator.nextCodepoint()) |char| try self.handleGotoChar(char);
            },
            else => self.finishMinor(),
        }
        return true;
    }

    fn gotoFileStart(self: *HelixEngine, extend: bool) !void {
        if (self.count_active) {
            // Helix `goto_file_start_impl` delegates a counted `gg`
            // to `goto_line_impl`; in select mode `extend_to_file_start`
            // passes the extend movement through.
            try self.gotoLine(self.takeCount(), extend);
        } else {
            self.recordJump();
            try self.gotoPosition(Position.init(1, 1), extend);
        }
    }

    fn gotoLastLine(self: *HelixEngine, extend: bool) !void {
        self.recordJump();
        try self.gotoPosition(Position.init(self.lastContentLine(), 1), extend);
    }

    fn gotoColumn(self: *HelixEngine, extend: bool) !void {
        const model = self.editor.model;
        const column = self.takeCount();
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        for (selections) |*selection| {
            const cursor = try helixSelection.cursorPosition(model, selection.*);
            const line = cursor.lineNumber;
            const target = Position.init(line, @min(column, self.lineMaxColumn(line)));
            if (extend) {
                selection.* = try helixSelection.putCursorPosition(model, selection.*, target, true);
            } else {
                selection.* = try helixSelection.ensureSelectionInvariants(
                    model,
                    Selection.init(target.lineNumber, target.column, target.lineNumber, target.column),
                );
            }
        }
        try self.setMovedSelections(selections);
    }

    fn handleGotoChar(self: *HelixEngine, char: u21) !void {
        defer if (self.mode == .goto_mode) self.finishMinor();
        for (goto_bindings) |binding| {
            if (binding.key != char) continue;
            if (binding.command(self.extendMode())) |command| {
                try self.dispatchCommand(command);
            } else if (self.last_selections.items.len > 0) {
                try self.setNormalizedSelections(self.last_selections.items);
            }
            break;
        }
    }

    fn handleMatchKey(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        if (self.pending_text_object) |around| {
            switch (event.key) {
                .escape => {
                    self.pending_text_object = null;
                    self.finishMinor();
                },
                .char => |char| {
                    self.pending_text_object = null;
                    try self.selectTextObject(around, char);
                    self.finishMinor();
                },
                .text => |text| {
                    self.pending_text_object = null;
                    var view = std.unicode.Utf8View.init(text) catch return true;
                    var iterator = view.iterator();
                    if (iterator.nextCodepoint()) |char| try self.selectTextObject(around, char);
                    self.finishMinor();
                },
                else => {
                    self.pending_text_object = null;
                    self.finishMinor();
                },
            }
            return true;
        }

        switch (event.key) {
            .escape => self.finishMinor(),
            .char => |char| {
                const command = commandForKey(&match_bindings, char) orelse {
                    self.finishMinor();
                    return true;
                };
                try self.dispatchCommand(command);
                if (command == .match_brackets) self.finishMinor();
            },
            .text => |text| {
                var view = std.unicode.Utf8View.init(text) catch return true;
                var iterator = view.iterator();
                // `ma`/`mi` and the object key can arrive in one text run.
                var remaining: usize = 2;
                while (remaining > 0 and self.mode == .match_mode) : (remaining -= 1) {
                    const char = iterator.nextCodepoint() orelse break;
                    var char_event = KeyInputEvent{ .key = .{ .char = char } };
                    _ = try self.handleMatchKey(&char_event);
                }
            },
            else => self.finishMinor(),
        }
        return true;
    }

    fn selectTextObject(self: *HelixEngine, around: bool, char: u21) !void {
        switch (char) {
            'w', 'W', 'p', 'm', '(', ')', '[', ']', '{', '}', '<', '>', '"', '\'', '`' => {},
            'f', 't', 'a', 'c', 'T', 'e' => return self.structural(.{ .action = if (around) .around else .inside, .kind = structure.Kind.fromKey(char), .count = self.takeCount() }),
            'g', 'x' => {
                self.structureMessage("Helix: text object unavailable");
                return;
            },
            else => return,
        }

        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);

        const updated = try self.allocator.alloc(Selection, normalized.len);
        defer self.allocator.free(updated);
        const count = self.takeCount();
        var found = false;
        for (normalized, updated) |selection, *result| {
            result.* = selection;
            const cursor = self.selectionCursor(selection);
            if (char == 'p') {
                result.* = self.paragraphObject(around, cursor, count);
            } else {
                const word = char == 'w' or char == 'W';
                const object = if (word)
                    try self.wordObject(around, char == 'W', cursor)
                else
                    try self.pairObject(around, @intCast(char), selection, count);
                const range = object orelse continue;
                result.* = if (!word and !self.selectionRange(selection).forward())
                    Selection.init(range.endLineNumber, range.endColumn, range.startLineNumber, range.startColumn)
                else
                    Selection.init(range.startLineNumber, range.startColumn, range.endLineNumber, range.endColumn);
            }
            found = true;
        }
        if (found) try self.setNormalizedSelections(updated);
    }

    fn wordObject(self: *HelixEngine, around: bool, big: bool, cursor: Position) !?Range {
        var value = try self.modelValue();
        defer value.deinit();
        const text = value.items;
        if (text.len == 0) return null;
        const pos = @min(self.editor.model.getOffsetAt(cursor), text.len);

        // Port of helix-core `textobject::textobject_word`.
        const word_start = findWordBoundary(text, pos, .backward, big);
        const word_end = blk: {
            if (pos >= text.len) break :blk pos;
            const ch = codepointAt(text, pos) orelse break :blk pos;
            const category = categoryOf(ch);
            if (category == .whitespace or category == .eol) break :blk pos;
            break :blk findWordBoundary(text, nextCharOffset(text, pos), .forward, big);
        };
        if (word_start == word_end) {
            return Range.fromPositions(self.editor.model.getPositionAt(word_start), self.editor.model.getPositionAt(word_end));
        }
        if (!around) {
            return Range.fromPositions(self.editor.model.getPositionAt(word_start), self.editor.model.getPositionAt(word_end));
        }

        var trailing: usize = word_end;
        while (trailing < text.len) {
            const ch = codepointAt(text, trailing) orelse break;
            if (isLineEndingCp(ch) or !isWhitespaceCp(ch)) break;
            trailing = nextCharOffset(text, trailing);
        }
        if (trailing > word_end) {
            return Range.fromPositions(self.editor.model.getPositionAt(word_start), self.editor.model.getPositionAt(trailing));
        }
        var leading = word_start;
        while (leading > 0) {
            const start = prevCodepointOffset(text, leading);
            const ch = codepointAt(text, start) orelse break;
            if (isLineEndingCp(ch) or !isWhitespaceCp(ch)) break;
            leading = start;
        }
        return Range.fromPositions(self.editor.model.getPositionAt(leading), self.editor.model.getPositionAt(word_end));
    }

    const BoundaryDirection = enum { forward, backward };

    /// Port of helix-core `textobject::find_word_boundary`.
    fn findWordBoundary(text: []const u8, start: usize, direction: BoundaryDirection, big: bool) usize {
        var pos = @min(start, text.len);
        var previous_category: CharCategory = switch (direction) {
            .forward => if (pos == 0) .whitespace else blk: {
                const ch = codepointAt(text, prevCodepointOffset(text, pos)) orelse break :blk .whitespace;
                break :blk categoryOf(ch);
            },
            .backward => if (pos == text.len) .whitespace else blk: {
                const ch = codepointAt(text, pos) orelse break :blk .whitespace;
                break :blk categoryOf(ch);
            },
        };
        while (true) {
            if (direction == .forward) {
                if (pos >= text.len) return pos;
                const ch = codepointAt(text, pos) orelse return pos;
                const category = categoryOf(ch);
                if (category == .eol or category == .whitespace) return pos;
                if (!big and category != previous_category and pos != 0 and pos != text.len) return pos;
                pos = nextCharOffset(text, pos);
                previous_category = category;
            } else {
                if (pos == 0) return pos;
                const next_pos = prevCodepointOffset(text, pos);
                const ch = codepointAt(text, next_pos) orelse return pos;
                const category = categoryOf(ch);
                if (category == .eol or category == .whitespace) return pos;
                if (!big and category != previous_category and pos != 0 and pos != text.len) return pos;
                pos = next_pos;
                previous_category = category;
            }
        }
    }

    // textobject::textobject_paragraph uses rope_is_line_ending. A bare
    // line ending and the empty slice at EOF qualify, spaces and tabs do not.
    fn paragraphLineEmpty(self: *HelixEngine, line: usize) bool {
        return self.lineMaxColumn(line) == 1;
    }

    fn previousParagraphStart(self: *HelixEngine, start: usize) usize {
        var line = start;
        while (line > 1 and self.paragraphLineEmpty(line - 1)) line -= 1;
        while (line > 1 and !self.paragraphLineEmpty(line - 1)) line -= 1;
        return line;
    }

    fn paragraphObject(self: *HelixEngine, around: bool, cursor: Position, count: usize) Selection {
        const last = self.editor.model.getLineCount();
        var line = cursor.lineNumber;
        // Helix 25.07.1 checks the preceding line for both transitions.
        const previous = self.paragraphLineEmpty(@max(line - 1, 1));
        const current = self.paragraphLineEmpty(line);
        var start = line + @as(usize, @intFromBool(previous != current));
        if (current and !previous) {
            // The cursor is on the paragraph's terminating blank line.
            line += 1;
        } else {
            start = self.previousParagraphStart(start);
        }
        var done: usize = 0;
        for (0..count) |_| {
            if (line > last) break;
            const first = line;
            while (line <= last and !self.paragraphLineEmpty(line)) line += 1;
            if (line != first) done += 1;
            while (line <= last and self.paragraphLineEmpty(line)) line += 1;
        }
        if (done != count and line > last) start = self.previousParagraphStart(start);
        if (!around) {
            while (line > 1 and self.paragraphLineEmpty(line - 1)) line -= 1;
        }
        return self.selectionFromRange(.{ .anchor = self.lineStartOffset(start), .head = self.lineStartOffset(line) });
    }

    fn pairObject(self: *HelixEngine, around: bool, char: u8, selection: Selection, count: usize) !?Range {
        const cursor = self.selectionCursor(selection);
        if (char == 'm') return self.closestSurround(around, cursor, count);
        const pair = surroundPair(char);
        if (pair.open != pair.close) {
            if (try bracket_text_objects.ofType(self.editor.model, cursor, &.{pair.open}, &.{pair.close})) |inner| {
                const result = try self.enclosingPair(inner, count, char) orelse return null;
                return if (around) result.around() else result.inside();
            }
        }
        // Plain-text fallback for quotes and pairs outside the language
        // configuration, shared with the delete/replace surround commands.
        var value = try self.modelValue();
        defer value.deinit();
        const offsets = try self.findSurroundOffsets(value.items, self.selectionRange(selection), char, count) orelse return null;
        const start = if (around) offsets.open else helixSelection.nextGraphemeBoundary(value.items, offsets.open);
        const end = if (around) helixSelection.nextGraphemeBoundary(value.items, offsets.close) else offsets.close;
        return Range.fromPositions(self.editor.model.getPositionAt(start), self.editor.model.getPositionAt(end));
    }

    fn enclosingPair(self: *HelixEngine, inner: bracket_text_objects.Pair, count: usize, char: ?u8) !?bracket_text_objects.Pair {
        var pair = inner;
        var remaining = count;
        while (remaining > 1) {
            const outside = pair.open.getStartPosition();
            const parent = self.editor.model.bracketPairs().findEnclosingBrackets(outside, null) orelse return null;
            if (!parent[0].getStartPosition().isBefore(outside)) return null;
            pair = .{ .open = parent[0], .close = parent[1] };
            if (char) |ch| {
                const content = try self.editor.model.getValueInRange(pair.open, null);
                defer content.deinit();
                if (!std.mem.eql(u8, content.items, &.{surroundPair(ch).open})) continue;
            }
            remaining -= 1;
        }
        return pair;
    }

    fn quoteObject(self: *HelixEngine, around: bool, quote: u8, cursor: Position) !?Range {
        const content = try self.editor.model.getLineContent(cursor.lineNumber);
        defer content.deinit();
        if (content.items.len == 0) return null;
        const position = @min(cursor.column -| 1, content.items.len - 1);

        var open_index: ?usize = null;
        var close_index: ?usize = null;
        if (content.items[position] == quote and !isEscaped(content.items, position)) {
            var index = position;
            while (index > 0) {
                index -= 1;
                if (content.items[index] == quote and !isEscaped(content.items, index)) {
                    open_index = index;
                    close_index = position;
                    break;
                }
            }
            if (open_index == null) {
                index = position + 1;
                while (index < content.items.len) : (index += 1) {
                    if (content.items[index] == quote and !isEscaped(content.items, index)) {
                        open_index = position;
                        close_index = index;
                        break;
                    }
                }
            }
        } else {
            var index = position;
            while (index > 0) {
                index -= 1;
                if (content.items[index] == quote and !isEscaped(content.items, index)) {
                    open_index = index;
                    break;
                }
            }
            const start = open_index orelse return null;
            index = start + 1;
            while (index < content.items.len) : (index += 1) {
                if (content.items[index] == quote and !isEscaped(content.items, index)) {
                    close_index = index;
                    break;
                }
            }
        }
        const start = open_index orelse return null;
        const end = close_index orelse return null;
        const start_offset = if (around) start else start + 1;
        const end_offset = if (around) end + 1 else end;
        return Range.fromPositions(
            Position.init(cursor.lineNumber, start_offset + 1),
            Position.init(cursor.lineNumber, end_offset + 1),
        );
    }

    fn closestSurround(self: *HelixEngine, around: bool, cursor: Position, count: usize) !?Range {
        var best_outer: ?Range = null;
        var best_inner: ?Range = null;
        var best_span: usize = std.math.maxInt(usize);

        if (bracket_text_objects.closest(self.editor.model, cursor)) |pair| {
            const outer_range = pair.around();
            if (outer_range.containsPosition(&cursor)) {
                best_outer = outer_range;
                best_inner = pair.inside();
                best_span = self.editor.model.getOffsetAt(outer_range.getEndPosition()) -
                    self.editor.model.getOffsetAt(outer_range.getStartPosition());
            }
        }

        const quote_chars = [_]u8{ '"', '\'', '`' };
        for (quote_chars) |quote| {
            const outer_range = try self.quoteObject(true, quote, cursor) orelse continue;
            if (!outer_range.containsPosition(&cursor)) continue;
            const span = self.editor.model.getOffsetAt(outer_range.getEndPosition()) -
                self.editor.model.getOffsetAt(outer_range.getStartPosition());
            if (span >= best_span) continue;
            const inner = try self.quoteObject(false, quote, cursor) orelse continue;
            best_outer = outer_range;
            best_inner = inner;
            best_span = span;
        }
        if (count == 1) return if (around) best_outer else best_inner;
        const outer = best_outer orelse return null;
        const inner = best_inner orelse return null;
        const pair = try self.enclosingPair(.{
            .open = Range.fromPositions(outer.startPosition(), inner.startPosition()),
            .close = Range.fromPositions(inner.endPosition(), outer.endPosition()),
        }, count, null) orelse return null;
        return if (around) pair.around() else pair.inside();
    }

    fn handleViewKey(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        switch (event.key) {
            .char, .backspace => {
                for (view_bindings) |binding| {
                    if (binding.key.matches(event) or (binding.alias != null and binding.alias.?.matches(event))) {
                        try self.dispatchCommand(binding.command);
                        break;
                    }
                }
                if (!self.sticky_view) self.finishMinor();
            },
            .text => |text| {
                if (text.len > 0) {
                    var char_event = KeyInputEvent{ .key = .{ .char = text[0] } };
                    _ = try self.handleViewKey(&char_event);
                }
            },
            else => self.finishMinor(),
        }
        return true;
    }

    fn handleWindowKey(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        switch (event.key) {
            .escape => self.finishMinor(),
            .char => |char| {
                defer self.cancelKeymap();
                if (keymap.windowAction(.helix, char)) |action| {
                    try action.execute(self.window, self.commands);
                    if (action == .wclose) self.editor_closed = true;
                } else if (commandForKey(&window_files, char)) |command| {
                    try self.dispatchCommand(command);
                } else self.window.setMessage("Helix: window command unavailable");
            },
            .text => |text| {
                if (text.len > 0) {
                    var char_event = KeyInputEvent{ .key = .{ .char = text[0] } };
                    _ = try self.handleWindowKey(&char_event);
                }
            },
            else => self.finishMinor(),
        }
        return true;
    }

    fn handleSpaceKey(self: *HelixEngine, event: *const KeyInputEvent) !bool {
        switch (event.key) {
            .escape => self.finishMinor(),
            .char => |char| {
                defer if (self.mode == .space_mode) self.finishMinor();
                for (space_bindings) |binding| {
                    if (binding.key != char and (binding.alias orelse binding.key) != char) continue;
                    if (event.mods.ctrl or binding.alt != event.mods.alt) continue;
                    const command = binding.command orelse {
                        self.mode = .window_mode;
                        return true;
                    };
                    try self.dispatchCommand(command);
                    break;
                } else self.window.setMessage("Helix: command unavailable");
            },
            .text => |text| {
                if (text.len > 0) {
                    var char_event = KeyInputEvent{ .key = .{ .char = text[0] } };
                    _ = try self.handleSpaceKey(&char_event);
                }
            },
            else => self.finishMinor(),
        }
        return true;
    }

    /// Helix selects the diagnostic range, independently of the marker list ordering.
    fn diagnosticBoundary(self: *HelixEngine, last: bool) !void {
        const ranges = try self.editor.diagnosticRanges(self.allocator);
        defer self.allocator.free(ranges);
        if (ranges.len == 0) return;
        var target = ranges[0];
        for (ranges[1..]) |range| {
            const order = @import("../../../common/core/range.zig").compareRangesUsingStarts(&range, &target);
            if (if (last) order > 0 else order < 0) target = range;
        }
        try self.setNormalizedSelections(&.{Selection.fromPositions(target.getStartPosition(), target.getEndPosition())});
        self.editor.revealRange(target);
    }

    fn changeSelection(self: *HelixEngine, change: modal_host.LineRange) !Selection {
        const start = self.editor.model.getPositionAt(self.lineStartOffset(change.startLineNumber));
        const end = if (change.isEmpty())
            try helixSelection.nextGraphemePosition(self.editor.model, start)
        else
            self.editor.model.getPositionAt(self.lineStartOffset(change.endLineNumberExclusive));
        return Selection.fromPositions(start, end);
    }

    fn gotoChange(self: *HelixEngine, command: Command, count: usize) !void {
        if (self.editor.diff_navigation) |diff| {
            if (command == .goto_first_change or command == .goto_last_change) {
                try diff.reveal_boundary(diff.context, command == .goto_last_change);
            } else {
                const next = command == .goto_next_change;
                const id = if (diff.multi)
                    (if (next) "multiDiffEditor.goToNextChange" else "multiDiffEditor.goToPreviousChange")
                else
                    (if (next) "workbench.action.compareEditor.nextChange" else "workbench.action.compareEditor.previousChange");
                for (0..count) |_| _ = try self.commands.execute(id);
            }
            // VS Code's goToDiff always moves the modified editor. Give
            // that cursor focus even when invoked from the original pane.
            _ = try self.commands.execute("workbench.action.compareEditor.focusPrimarySide");
            self.editor_closed = !diff.is_active(diff.context, &self.editor);
            return;
        }
        // Helix diff::next_hunk/prev_hunk skip the current hunk and never wrap.
        const changes = try self.editor.modifiedRanges(self.allocator) orelse {
            self.window.setMessage("Helix: diff is not available in current buffer");
            return;
        };
        defer self.allocator.free(changes);
        if (changes.len == 0) return;
        if (command == .goto_first_change or command == .goto_last_change) {
            const index = if (command == .goto_first_change) 0 else changes.len - 1;
            return self.setNormalizedSelections(&.{try self.changeSelection(changes[index])});
        }

        const forward = command == .goto_next_change;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        for (selections) |*selection| {
            const line = (try helixSelection.cursorPosition(self.editor.model, selection.*)).lineNumber;
            const index = if (forward) blk: {
                for (changes, 0..) |change, i| {
                    if (change.startLineNumber > line) break :blk @min(i +| (count - 1), changes.len - 1);
                }
                continue;
            } else blk: {
                var i = changes.len;
                while (i > 0) {
                    i -= 1;
                    if (changes[i].endLineNumberExclusive <= line and changes[i].startLineNumber < line)
                        break :blk i -| (count - 1);
                }
                continue;
            };
            const target = try self.changeSelection(changes[index]);
            const start = target.getStartPosition();
            const end = target.getEndPosition();
            if (self.extendMode()) {
                const anchor = selection.getSelectionStart();
                selection.* = Selection.fromPositions(anchor, if (end.isBefore(anchor)) start else end);
            } else selection.* = if (forward) target else Selection.fromPositions(end, start);
        }
        try self.setMovedSelections(selections);
    }

    fn gotoDiagnostic(self: *HelixEngine, forward: bool) !void {
        self.last_motion = if (forward) .bracket_next else .bracket_prev;
        _ = try self.commands.execute(if (forward) "editor.action.marker.next" else "editor.action.marker.prev");
    }

    fn handleBracketKey(self: *HelixEngine, event: *const KeyInputEvent, forward: bool) !bool {
        switch (event.key) {
            .escape => self.finishMinor(),
            .char => |char| {
                for (bracket_bindings) |binding| {
                    if (binding.key != char) continue;
                    try self.dispatchCommand(if (forward) binding.right else binding.left);
                    break;
                } else self.window.setMessage("Helix: unimpaired motion unavailable");
                self.finishMinor();
            },
            .text => |text| {
                if (text.len > 0) {
                    var char_event = KeyInputEvent{ .key = .{ .char = text[0] } };
                    _ = try self.handleBracketKey(&char_event, forward);
                } else {
                    self.finishMinor();
                }
            },
            else => self.finishMinor(),
        }
        return true;
    }

    fn execute(self: *HelixEngine, id: []const u8) !void {
        self.recordJump();
        _ = try self.commands.execute(id);
    }

    fn alignView(self: *HelixEngine, where: enum { center, top, bottom }) void {
        const height = self.editor.textHeight();
        const cursor_view = self.scrollCursorLine();
        // Helix `align_view` measures from the last visible line.
        const last_line_height = height -| 1;
        const top = switch (where) {
            .center => cursor_view -| (last_line_height / 2),
            .top => cursor_view,
            .bottom => cursor_view -| last_line_height,
        };
        _ = self.editor.setTopViewLine(@max(top, 1));
    }

    fn viewportTarget(self: *HelixEngine, where: enum { top, middle, bottom }, count: usize) !Position {
        const height = self.editor.textHeight();
        const view_count = self.editor.viewLineCount();
        const top = self.editor.topViewLine();
        const last_view_line = @min(top +| (height -| 1), view_count);
        const last_visual_line = last_view_line -| top;
        const scrolloff = @min(HELIX_SCROLLOFF, (height -| 1) / 2);
        const count_offset = @max(count, 1) - 1;
        const offset = switch (where) {
            .top => scrolloff + count_offset,
            .middle => last_visual_line / 2,
            .bottom => last_visual_line -| (scrolloff + count_offset),
        };
        const target_offset = @min(@max(offset, scrolloff), last_visual_line -| scrolloff);
        const target_view = @min(top + target_offset, view_count);
        const line = @min(self.editor.modelLineNumber(target_view), self.editor.model.getLineCount());
        return self.firstNonBlank(line);
    }

    // ------------------------------------------------------------------
    // Line-oriented edits and selection filters
    // ------------------------------------------------------------------

    /// Helix `add_newline_above/below`: insert a line ending at the start
    /// (above) or end (below) of every selection's line range.
    fn addNewline(self: *HelixEngine, above: bool) !void {
        const count = @max(self.takeCount(), 1);
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        const eol: []const u8 = if (self.editor.model.getEOL() == .CRLF) "\r\n" else "\n";
        const newlines = try self.repeatText(eol, count);
        defer self.allocator.free(newlines);
        const changes = try self.allocator.alloc(helixSelection.Change, normalized.len);
        defer self.allocator.free(changes);
        const edits = try self.allocator.alloc(PendingEdit, normalized.len);
        defer self.allocator.free(edits);
        for (normalized, changes, edits) |selection, *change, *edit| {
            const lines = helixSelection.lineRange(selection);
            const offset = self.lineStartOffset(if (above) lines.first else lines.last + 1);
            const position = self.editor.model.getPositionAt(offset);
            change.* = .{ .start = offset, .end = offset, .inserted_len = newlines.len };
            edit.* = .{ .range = Range.fromPositions(position, position), .text = newlines };
        }
        try self.applyMappedEdits(normalized, edits, changes);
    }

    /// Map the original ranges before applying the edits. The primary
    /// selection can occur anywhere in the document, so sort the changes
    /// before mapping their offsets.
    fn applyMappedEdits(self: *HelixEngine, selections: []const Selection, edits: []const PendingEdit, changes: []helixSelection.Change) !void {
        if (edits.len == 0) return;
        std.mem.sortUnstable(helixSelection.Change, changes, {}, helixSelection.Change.lessThan);
        var mapper = try helixSelection.OffsetMapper.init(self.allocator, changes);
        defer mapper.deinit(self.allocator);
        const ranges = try self.allocator.alloc(helixSelection.Range, selections.len);
        defer self.allocator.free(ranges);
        for (selections, ranges) |selection, *range| {
            range.* = mapper.mapRange(self.selectionRange(selection));
        }
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits, .cursor_start);
        const updated = try self.allocator.alloc(Selection, ranges.len);
        defer self.allocator.free(updated);
        for (ranges, updated) |range, *selection| selection.* = self.selectionFromRange(range);
        try self.setMovedSelections(updated);
    }

    fn lineSelections(self: *HelixEngine, selections: []const Selection) ![]Selection {
        const result = try self.allocator.alloc(Selection, selections.len);
        errdefer self.allocator.free(result);
        for (selections, 0..) |selection, index| {
            const range = try self.lineBoundsRange(selection, false);
            result[index] = Selection.init(range.startLineNumber, range.startColumn, range.endLineNumber, range.endColumn);
        }
        return result;
    }

    fn indentSelections(self: *HelixEngine, indent: bool, count: usize) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);
        // Helix commands.rs: get_lines, indent and unindent. Use the host
        // model's configured indentation style, but map the original Helix
        // ranges through the transaction instead of selecting whole lines.
        const options = self.editor.model.getOptions();
        const indent_width = if (options.insertSpaces) options.indentSize else options.tabSize;
        const levels = @max(count, 1);
        const indent_text = try self.allocator.alloc(u8, if (!indent) 0 else if (options.insertSpaces) indent_width * levels else levels);
        defer self.allocator.free(indent_text);
        @memset(indent_text, if (options.insertSpaces) ' ' else '\t');
        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var changes: ArrayList(helixSelection.Change) = .empty;
        defer changes.deinit(self.allocator);
        // get_lines sorts and deduplicates the affected lines. The primary
        // selection is first in normalized even when it is below the others.
        var lines: ArrayList(usize) = .empty;
        defer lines.deinit(self.allocator);
        for (normalized) |selection| {
            const bounds = helixSelection.lineRange(selection);
            for (bounds.first..bounds.last + 1) |line| try lines.append(self.allocator, line);
        }
        std.mem.sortUnstable(usize, lines.items, {}, std.sort.asc(usize));
        for (lines.items, 0..) |line, index| {
            if (index > 0 and lines.items[index - 1] == line) continue;
            var content = try self.editor.model.getLineContent(line);
            defer content.deinit();
            const start = self.lineStartOffset(line);
            if (indent) {
                if (std.mem.trim(u8, content.items, " \t\r\n").len == 0) continue;
                try edits.append(self.allocator, .{ .range = Range.init(line, 1, line, 1), .text = indent_text });
                try changes.append(self.allocator, .{ .start = start, .end = start, .inserted_len = indent_text.len });
            } else {
                var width: usize = 0;
                var removed: usize = 0;
                for (content.items) |byte| {
                    switch (byte) {
                        ' ' => width += 1,
                        '\t' => width = (width / options.tabSize + 1) * options.tabSize,
                        else => break,
                    }
                    removed += 1;
                    if (width >= indent_width * levels) break;
                }
                if (removed == 0) continue;
                try edits.append(self.allocator, .{ .range = Range.init(line, 1, line, removed + 1), .text = "" });
                try changes.append(self.allocator, .{ .start = start, .end = start + removed, .inserted_len = 0 });
            }
        }
        self.mode = .normal;
        if (edits.items.len == 0) return;
        try self.applyMappedEdits(normalized, edits.items, changes.items);
    }

    fn formatSelections(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);
        const line_selections = try self.lineSelections(normalized);
        defer self.allocator.free(line_selections);

        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.setSelections(line_selections);
        const ok = try self.commands.execute("editor.action.formatSelection");
        if (!ok) {
            _ = try self.commands.execute("editor.action.formatDocument");
        }
        const updated = try self.lineSelections(normalized);
        defer self.allocator.free(updated);
        try self.setNormalizedSelections(updated);
    }

    fn toggleComments(self: *HelixEngine) !void {
        defer self.exitSelectMode();
        try self.applyLineCommand("editor.action.commentLine");
    }

    fn toggleBlockComments(self: *HelixEngine) !void {
        const service = self.editor.model.bracketPairs().languageConfigurationService;
        if (service.resolved(self.editor.language_id)) |configuration| {
            if (configuration.comments) |comments| {
                if (comments.blockCommentStartToken == null and comments.lineCommentToken != null) return self.toggleComments();
            }
        }
        defer self.exitSelectMode();
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.setSelections(normalized);
        _ = try self.commands.execute("editor.action.blockComment");
    }

    fn applyLineCommand(self: *HelixEngine, command: []const u8) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);
        const line_selections = try self.lineSelections(normalized);
        defer self.allocator.free(line_selections);

        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.setSelections(line_selections);
        _ = try self.commands.execute(command);
        const updated = try self.lineSelections(normalized);
        defer self.allocator.free(updated);
        try self.setNormalizedSelections(updated);
    }

    fn lineCommentToken(self: *HelixEngine) ?[]const u8 {
        const service = self.editor.model.bracketPairs().languageConfigurationService;
        const configuration = service.resolved(self.editor.language_id) orelse return null;
        const comments = configuration.comments orelse return null;
        return comments.lineCommentToken;
    }

    fn leadingCommentToken(content: []const u8, token: []const u8) bool {
        var index: usize = 0;
        while (index < content.len and (content[index] == ' ' or content[index] == '\t')) index += 1;
        if (index + token.len > content.len) return false;
        return std.mem.eql(u8, content[index .. index + token.len], token);
    }

    fn joinSelections(self: *HelixEngine, select_space: bool) !void {
        var text_value = try self.modelValue();
        defer text_value.deinit();
        const text = text_value.items;
        const line_count = self.editor.model.getLineCount();
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var changes: ArrayList(helixSelection.Change) = .empty;
        defer changes.deinit(self.allocator);
        const line_comment = self.lineCommentToken();
        for (normalized) |selection| {
            const lines = helixSelection.lineRange(selection);
            const start_line = lines.first;
            var end_line = lines.last;
            if (start_line == end_line) {
                end_line = @min(end_line + 1, line_count);
            }
            var current_comment_token: ?[]const u8 = null;
            if (line_comment) |token| {
                const first = self.editor.model.getLineContent(start_line) catch null;
                if (first) |line| {
                    defer line.deinit();
                    if (leadingCommentToken(line.items, token)) current_comment_token = token;
                }
            }
            var line = start_line;
            while (line < end_line) : (line += 1) {
                const seg_start = self.lineEndOffset(line);
                var seg_end = self.lineStartOffset(line + 1);
                while (seg_end < text.len and (text[seg_end] == ' ' or text[seg_end] == '\t')) seg_end += 1;
                if (line_comment) |token| {
                    if (seg_end + token.len <= text.len and
                        std.mem.eql(u8, text[seg_end .. seg_end + token.len], token))
                    {
                        if (current_comment_token != null and
                            std.mem.eql(u8, current_comment_token.?, token))
                        {
                            seg_end += token.len;
                            while (seg_end < text.len and (text[seg_end] == ' ' or text[seg_end] == '\t')) seg_end += 1;
                        } else {
                            current_comment_token = token;
                        }
                    }
                }
                try changes.append(self.allocator, .{
                    .start = seg_start,
                    .end = seg_end,
                    .inserted_len = @intFromBool(seg_end != self.lineEndOffset(line + 1)),
                });
            }
        }
        if (changes.items.len == 0) return;

        // Helix join_selections_impl sorts and deduplicates joins. Multiple
        // selections on the same line replace the same break only once.
        std.mem.sort(helixSelection.Change, changes.items, {}, helixSelection.Change.lessThan);
        var ranges: ArrayList(helixSelection.Range) = .empty;
        defer ranges.deinit(self.allocator);
        var removed: usize = 0;
        for (changes.items) |change| {
            if (edits.items.len > 0 and changes.items[edits.items.len - 1].start == change.start) continue;
            changes.items[edits.items.len] = change;
            try edits.append(self.allocator, .{
                .range = Range.fromPositions(
                    self.editor.model.getPositionAt(change.start),
                    self.editor.model.getPositionAt(change.end),
                ),
                .text = if (change.inserted_len == 0) "" else " ",
            });
            if (select_space and change.inserted_len != 0) {
                try ranges.append(self.allocator, helixSelection.Range.point(change.start - removed));
            }
            removed += change.end - change.start - change.inserted_len;
        }
        changes.items.len = edits.items.len;

        // J maps the original ranges. Alt-J selects every inserted space,
        // falling back to the same mapping when all joined lines were blank.
        if (ranges.items.len == 0) {
            return self.applyMappedEdits(normalized, edits.items, changes.items);
        }
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .cursor_start);
        const mapped = try self.allocator.alloc(Selection, ranges.items.len);
        defer self.allocator.free(mapped);
        for (ranges.items, mapped) |range, *selection| selection.* = self.selectionFromRange(range);
        try self.setNormalizedSelections(mapped);
    }

    /// Offset of the newline ending a 1-based line (or the content end for the
    /// last line without a line ending); Helix `line_end_char_index`.
    fn lineEndOffset(self: *HelixEngine, line: usize) usize {
        return self.lineStartOffset(line) + (self.lineMaxColumn(line) - 1);
    }

    /// Helix `increment::integer`: decimal, hexadecimal, octal and binary
    /// numbers, with optional `_` separators, leading-zero width and
    /// saturation. The whole selected fragment must be the number.
    fn incrementText(allocator: Allocator, text: []const u8, amount: i64) !?[]u8 {
        if (text.len == 0 or text[0] == '_' or text[text.len - 1] == '_') return null;
        const radix: u8 = if (text.len >= 2 and text[0] == '0') switch (text[1]) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => 10,
        } else 10;
        const prefix_len: usize = if (radix == 10) 0 else 2;
        var digits: std.ArrayList(u8) = .empty;
        defer digits.deinit(allocator);
        var separators: std.ArrayList(usize) = .empty;
        defer separators.deinit(allocator);
        for (text[prefix_len..], prefix_len..) |byte, i| {
            if (byte == '_') {
                try separators.append(allocator, text.len - i - 1);
            } else {
                try digits.append(allocator, byte);
            }
        }
        if (digits.items.len == 0) return null;

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        if (radix == 10) {
            const parsed = std.fmt.parseInt(i128, digits.items, 10) catch return null;
            var buffer: [64]u8 = undefined;
            const incremented = parsed +| @as(i128, amount);
            const rendered = std.fmt.bufPrint(&buffer, "{d}", .{incremented}) catch return null;
            var digit_part = rendered;
            if (digit_part.len > 0 and digit_part[0] == '-') {
                try body.append(allocator, '-');
                digit_part = digit_part[1..];
            }
            // Helix preserves decimal width only for explicitly padded numbers.
            if (digits.items[0] == '0' or std.mem.startsWith(u8, digits.items, "-0")) {
                const width = digits.items.len -| @as(usize, @intFromBool(parsed < 0)) -| separators.items.len;
                try body.appendNTimes(allocator, '0', width -| digit_part.len);
            }
            try body.appendSlice(allocator, digit_part);
        } else {
            const parsed = std.fmt.parseInt(u128, digits.items, radix) catch return null;
            const signed: i128 = @bitCast(parsed);
            const value: u128 = @intCast(@max(0, signed +| @as(i128, amount)));
            try body.appendSlice(allocator, text[0..prefix_len]);
            var lower: usize = 0;
            var upper: usize = 0;
            for (digits.items) |byte| {
                if (std.ascii.isLower(byte)) lower += 1;
                if (std.ascii.isUpper(byte)) upper += 1;
            }
            var rendered_buffer: [128]u8 = undefined;
            const rendered = switch (radix) {
                2 => std.fmt.bufPrint(&rendered_buffer, "{b}", .{value}) catch return null,
                8 => std.fmt.bufPrint(&rendered_buffer, "{o}", .{value}) catch return null,
                16 => if (upper > lower)
                    std.fmt.bufPrint(&rendered_buffer, "{X}", .{value}) catch return null
                else
                    std.fmt.bufPrint(&rendered_buffer, "{x}", .{value}) catch return null,
                else => unreachable,
            };
            const pad = digits.items.len -| rendered.len;
            try body.appendNTimes(allocator, '0', pad);
            try body.appendSlice(allocator, rendered);
        }

        // Restore separators from right to left, then extend the leftmost
        // grouping when a carry adds digits (helix-core/increment/integer.rs).
        const offsets = separators.items;
        var remaining = offsets.len;
        while (remaining > 0) {
            remaining -= 1;
            const offset = offsets[remaining];
            if (offset < body.items.len) try body.insert(allocator, body.items.len - offset, '_');
        }
        if (body.items.len > text.len and offsets.len != 0) {
            const spacing = if (offsets.len > 1) offsets[0] - offsets[1] - 1 else offsets[0];
            var first = std.mem.indexOfScalar(u8, body.items, '_') orelse body.items.len;
            while (spacing != 0 and first > prefix_len + spacing) {
                first -= spacing;
                try body.insert(allocator, first, '_');
            }
        }
        return try body.toOwnedSlice(allocator);
    }

    fn incrementNumbers(self: *HelixEngine, delta: i64, count: usize) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }
        try owned.ensureTotalCapacity(self.allocator, normalized.len);
        // commands::increment_impl counts every range in document order,
        // including non-numeric ranges that only need their positions mapped.
        const step: i64 = if (self.takeRegister() == '#') delta else 0;
        var amount = delta * @as(i64, @intCast(@max(count, 1)));
        const primary = documentOrder(normalized);
        const ranges = try self.allocator.alloc(helixSelection.Range, normalized.len);
        defer self.allocator.free(ranges);
        var old_end: usize = 0;
        var new_end: usize = 0;
        for (normalized, ranges) |selection, *updated| {
            const range = self.selectionRange(selection);
            const start = new_end + (range.from() - old_end);
            old_end = range.upper();
            const target = Range.fromPositions(selection.getStartPosition(), selection.getEndPosition());
            const text = try self.rangeText(target);
            defer self.allocator.free(text);
            const replacement = try incrementText(self.allocator, text, amount);
            amount +|= step;
            if (replacement) |value| {
                owned.appendAssumeCapacity(value);
                try edits.append(self.allocator, .{ .range = target, .text = value });
            }
            new_end = start + (replacement orelse text).len;
            updated.* = .{ .anchor = start, .head = new_end };
        }
        if (edits.items.len == 0) return;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .cursor_start);
        for (normalized, ranges) |*selection, range| selection.* = self.selectionFromRange(range);
        primaryFirst(Selection, normalized, primary);
        try self.setSelections(normalized);
        self.exitSelectMode();
    }

    fn copySelection(self: *HelixEngine, down: bool) !void {
        // Helix `copy_selection_on_line`: add selections on adjacent lines at
        // the same visual columns. It never edits text.
        const model = self.editor.model;
        const line_count = model.getLineCount();
        const count = @max(self.takeCount(), 1);
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeInPlace(selections);
        try self.rememberSelections(normalized);
        // `getSelections` and normalization keep Helix's primary at index 0.

        var result: std.ArrayList(Selection) = .empty;
        defer result.deinit(self.allocator);
        try result.ensureTotalCapacity(self.allocator, normalized.len * (count + 1));
        var primary_selection: Selection = if (normalized.len > 0) normalized[0] else Selection.init(1, 1, 1, 1);
        for (normalized, 0..) |selection, selection_index| {
            const raw_anchor = selection.getSelectionStart();
            const raw_head = selection.getPosition();
            const forward = Position.compare(raw_anchor, raw_head) < 0;
            // Helix treats the range head as exclusive for this command.
            const head_position = if (forward)
                try helixSelection.prevGraphemePosition(model, raw_head)
            else
                raw_head;
            const anchor_position = if (forward)
                raw_anchor
            else
                try helixSelection.prevGraphemePosition(model, raw_anchor);
            const height = @max(head_position.lineNumber, anchor_position.lineNumber) -
                @min(head_position.lineNumber, anchor_position.lineNumber) + 1;
            result.appendAssumeCapacity(selection);

            var copies: usize = 0;
            var i: usize = 0;
            while (copies < count and i < line_count * 2 + 1) : (i += 1) {
                const offset = (i + 1) * height;
                const anchor_line = if (down)
                    anchor_position.lineNumber + offset
                else
                    anchor_position.lineNumber -| offset;
                const head_line = if (down)
                    head_position.lineNumber + offset
                else
                    head_position.lineNumber -| offset;
                if (anchor_line == 0 or head_line == 0) break;
                if (anchor_line > line_count or head_line > line_count) break;
                // Helix skips lines that are too short.
                if (anchor_position.column > self.lineMaxColumn(anchor_line) or
                    head_position.column > self.lineMaxColumn(head_line))
                {
                    continue;
                }
                const anchor_target = Position.init(anchor_line, anchor_position.column);
                const head_target = Position.init(head_line, head_position.column);
                const copied = try helixSelection.putCursorPosition(
                    model,
                    Selection.init(anchor_target.lineNumber, anchor_target.column, anchor_target.lineNumber, anchor_target.column),
                    head_target,
                    true,
                );
                const ensured = try helixSelection.ensureSelectionInvariants(model, copied);
                if (selection_index == 0) primary_selection = ensured;
                result.appendAssumeCapacity(ensured);
                copies += 1;
            }
        }
        // Helix normalizes the new selection set and keeps the copy of the
        // primary range primary.
        const normalized_result = try self.normalizeInPlaceWithPrimary(result.items, primary_selection);
        try self.setSelections(if (normalized_result.len == 0) &.{Selection.init(1, 1, 1, 1)} else normalized_result);
    }

    fn splitSelectionsOnNewlines(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeInPlace(selections);
        try self.rememberSelections(normalized);

        var result: std.ArrayList(Selection) = .empty;
        defer result.deinit(self.allocator);
        for (normalized) |selection| {
            if (selection.isEmpty()) {
                try result.append(self.allocator, selection);
                continue;
            }
            const start = selection.getStartPosition();
            const end = selection.getEndPosition();
            if (start.lineNumber == end.lineNumber) {
                try result.append(self.allocator, Selection.init(start.lineNumber, start.column, end.lineNumber, end.column));
                continue;
            }
            try result.ensureUnusedCapacity(self.allocator, end.lineNumber - start.lineNumber + 1);
            // Helix `split_on_newline` excludes the line ending from each
            // piece; TextModel columns already exclude LF and CRLF.
            result.appendAssumeCapacity(Selection.init(
                start.lineNumber,
                start.column,
                start.lineNumber,
                self.lineMaxColumn(start.lineNumber),
            ));
            var line = start.lineNumber + 1;
            while (line < end.lineNumber) : (line += 1) {
                result.appendAssumeCapacity(Selection.init(line, 1, line, self.lineMaxColumn(line)));
            }
            if (end.column > 1) {
                result.appendAssumeCapacity(Selection.init(end.lineNumber, 1, end.lineNumber, end.column));
            }
        }
        try self.setMovedSelections(result.items);
    }

    // Helix trim_selections changes the selection bounds, never the text.
    fn trimSelections(self: *HelixEngine) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        var value = try self.modelValue();
        defer value.deinit();
        const text = value.items;
        var kept: usize = 0;
        var primary_kept = false;
        for (normalized, 0..) |selection, index| {
            const range = self.selectionRange(selection);
            var start = range.from();
            var end = range.upper();
            while (start < end and trimWhitespace(codepointAt(text, start) orelse break)) {
                start = nextCodepointOffset(text, start);
            }
            if (start == end) continue;
            while (end > start) {
                const prev = prevCodepointOffset(text, end);
                if (!trimWhitespace(codepointAt(text, prev) orelse break)) break;
                end = prev;
            }
            normalized[kept] = self.selectionFromRange(if (range.forward())
                .{ .anchor = start, .head = end }
            else
                .{ .anchor = end, .head = start });
            if (index == 0) primary_kept = true;
            kept += 1;
        }
        if (kept == 0) {
            try self.collapseSelection();
            return self.keepPrimary();
        }
        if (!primary_kept) std.mem.rotate(Selection, normalized[0..kept], kept - 1);
        try self.setNormalizedSelections(normalized[0..kept]);
    }

    fn mergeSelections(self: *HelixEngine, consecutive_only: bool) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        if (normalized.len <= 1) return;
        if (!consecutive_only) {
            var start = normalized[0].getStartPosition();
            var end = normalized[0].getEndPosition();
            for (normalized[1..]) |selection| {
                if (selection.getStartPosition().isBefore(start)) start = selection.getStartPosition();
                if (end.isBefore(selection.getEndPosition())) end = selection.getEndPosition();
            }
            try self.setNormalizedSelections(&[_]Selection{Selection.init(start.lineNumber, start.column, end.lineNumber, end.column)});
            return;
        }
        var result: std.ArrayList(Selection) = .empty;
        defer result.deinit(self.allocator);
        var current = normalized[0];
        for (normalized[1..]) |selection| {
            if (Position.compare(selection.getStartPosition(), current.getEndPosition()) <= 0) {
                const end = if (current.getEndPosition().isBefore(selection.getEndPosition())) selection.getEndPosition() else current.getEndPosition();
                current = Selection.init(current.getStartPosition().lineNumber, current.getStartPosition().column, end.lineNumber, end.column);
            } else {
                try result.append(self.allocator, current);
                current = selection;
            }
        }
        try result.append(self.allocator, current);
        try self.setNormalizedSelections(result.items);
    }

    fn matchBracket(self: *HelixEngine) !void {
        const model = self.editor.model;
        const extend = self.extendMode();
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        var found = false;
        for (selections) |*selection| {
            const position = try helixSelection.cursorPosition(model, selection.*);
            const pair = model.bracketPairs().matchBracket(position, null) orelse continue;
            const opening = pair[0];
            const closing = pair[1];
            const target = if (opening.containsPosition(&position)) closing.startPosition() else opening.startPosition();
            selection.* = if (extend)
                try helixSelection.putCursorPosition(model, selection.*, target, true)
            else
                try helixSelection.ensureSelectionInvariants(
                    model,
                    Selection.init(target.lineNumber, target.column, target.lineNumber, target.column),
                );
            found = true;
        }
        if (!found) return;
        self.recordJump();
        try self.setMovedSelections(selections);
    }

    fn openSplit(self: *HelixEngine, command: Command) !void {
        const horizontal = command == .hsplit_new or command == .goto_file_hsplit;
        const scratch = command == .hsplit_new or command == .vsplit_new;
        const path = if (scratch) null else (try self.pathUnderCursor()) orelse return;
        defer if (path) |text| self.allocator.free(text);
        if (!try self.commands.execute(if (horizontal) "workbench.action.splitEditorDown" else "workbench.action.splitEditorRight")) return;
        if (path) |text| {
            self.recordJump();
            try self.window.openPath(text);
        } else {
            _ = try self.commands.execute("workbench.action.files.newUntitledFile");
        }
    }

    fn gotoFileUnderCursor(self: *HelixEngine) !void {
        const path = try self.pathUnderCursor() orelse return;
        defer self.allocator.free(path);
        self.recordJump();
        try self.window.openPath(path);
    }

    fn pathUnderCursor(self: *HelixEngine) !?[]u8 {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len > 0 and !selections[0].isEmpty()) {
            const text = try self.rangeText(Range.init(
                selections[0].startLineNumber,
                selections[0].startColumn,
                selections[0].endLineNumber,
                selections[0].endColumn,
            ));
            if (text.len > 0 and std.mem.indexOfAny(u8, text, " \t\r\n") == null) return text;
            self.allocator.free(text);
        }
        const head = if (selections.len > 0) selections[0].getPosition() else self.primaryHead();
        const content = try self.editor.model.getLineContent(head.lineNumber);
        defer content.deinit();
        var start = @min(head.column - 1, content.items.len);
        while (start > 0 and isWordByte(content.items[start - 1])) start -= 1;
        var end = @min(head.column - 1, content.items.len);
        while (end < content.items.len and isWordByte(content.items[end])) end += 1;
        if (end <= start) return null;
        return try self.allocator.dupe(u8, content.items[start..end]);
    }

    const SurroundPairOffsets = struct { open: usize, close: usize };

    /// Helix `surround::get_surround_pos` plain-text behavior: find the pair
    /// characters surrounding `range`, or the closest pair when `ch` is null.
    fn findSurroundOffsets(self: *HelixEngine, text: []const u8, range: helixSelection.Range, ch: ?u8, count: usize) !?SurroundPairOffsets {
        // Helix find_nth_pairs_pos rejects a range extending to EOF before
        // searching for the requested pair around its block cursor.
        if (ch != null and (text.len < 2 or range.upper() >= text.len)) return null;
        const cursor = range.cursor(text);
        if (ch == null) {
            const position = self.editor.model.getPositionAt(cursor);
            const around = try self.closestSurround(true, position, count) orelse return null;
            const open = self.editor.model.getOffsetAt(around.startPosition());
            const end = self.editor.model.getOffsetAt(around.endPosition());
            if (open >= end) return null;
            return .{ .open = open, .close = prevCodepointOffset(text, end) };
        }

        const pair = surroundPair(ch.?);
        // surround::find_nth_pairs_pos treats symmetric delimiters literally,
        // including escaped quotes, and rejects a cursor on the delimiter.
        if (pair.open == pair.close and text[cursor] == pair.open) return null;
        const open = nthDelimiter(text, cursor, pair.open, pair.close, count, false) orelse return null;
        const close = nthDelimiter(text, cursor, pair.close, pair.open, count, true) orelse return null;
        return .{ .open = open, .close = close };
    }

    fn nthDelimiter(text: []const u8, cursor: usize, target: u8, opposite: u8, count: usize, forward: bool) ?usize {
        if (text[cursor] == target) return cursor;
        var index = cursor;
        var depth: usize = 0;
        var remaining = count;
        while (if (forward) index + 1 < text.len else index > 0) {
            index = if (forward) index + 1 else index - 1;
            if (text[index] == target) {
                if (depth != 0) {
                    depth -= 1;
                } else {
                    remaining -= 1;
                    if (remaining == 0) return index;
                }
            } else if (text[index] == opposite) depth += 1;
        }
        return null;
    }

    fn applySurround(self: *HelixEngine, kind: SurroundKind, from: u8, to: u8, count: usize) !void {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const normalized = try self.normalizeSelections(selections);
        defer self.allocator.free(normalized);
        try self.rememberSelections(normalized);

        var edits: ArrayList(PendingEdit) = .empty;
        defer edits.deinit(self.allocator);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |text| self.allocator.free(text);
            owned.deinit(self.allocator);
        }

        if (kind == .add) {
            for (normalized) |selection| {
                const range = try self.effectiveRange(selection);
                const pair = surroundPair(from);
                var text: std.ArrayList(u8) = .empty;
                errdefer text.deinit(self.allocator);
                try text.append(self.allocator, pair.open);
                const inner = try self.rangeText(range);
                defer self.allocator.free(inner);
                try text.appendSlice(self.allocator, inner);
                try text.append(self.allocator, pair.close);
                const slice = try text.toOwnedSlice(self.allocator);
                try owned.append(self.allocator, slice);
                try edits.append(self.allocator, .{ .range = range, .text = slice });
            }
            if (edits.items.len == 0) return;
            self.beginUndoGroup();
            defer self.endUndoGroup();
            // Helix selects the original text plus both pair characters.
            try self.applyEditBatch(edits.items, .inserted_range);
            self.exitSelectMode();
            return;
        }

        var text_value = try self.modelValue();
        defer text_value.deinit();
        const text = text_value.items;

        var original_ranges: ArrayList(helixSelection.Range) = .empty;
        defer original_ranges.deinit(self.allocator);
        var found: std.ArrayList(usize) = .empty;
        defer found.deinit(self.allocator);
        var changes: ArrayList(helixSelection.Change) = .empty;
        defer changes.deinit(self.allocator);

        const replace_pair = surroundPair(to);
        var replace_open: [1]u8 = .{replace_pair.open};
        var replace_close: [1]u8 = .{replace_pair.close};

        for (normalized, 0..) |selection, index| {
            const range = self.selectionRange(selection);
            const lookup: ?u8 = if (from == 'm') null else from;
            const pair = try self.findSurroundOffsets(text, range, lookup, count) orelse continue;
            if (pair.open + 1 > pair.close or pair.close + 1 > text.len) continue;
            try original_ranges.append(self.allocator, range);
            try found.append(self.allocator, index);
            if (kind == .delete) {
                try edits.append(self.allocator, .{ .range = Range.fromPositions(
                    self.editor.model.getPositionAt(pair.open),
                    self.editor.model.getPositionAt(pair.open + 1),
                ), .text = "" });
                try edits.append(self.allocator, .{ .range = Range.fromPositions(
                    self.editor.model.getPositionAt(pair.close),
                    self.editor.model.getPositionAt(pair.close + 1),
                ), .text = "" });
                try changes.append(self.allocator, .{ .start = pair.open, .end = pair.open + 1, .inserted_len = 0 });
                try changes.append(self.allocator, .{ .start = pair.close, .end = pair.close + 1, .inserted_len = 0 });
            } else {
                var replacement: std.ArrayList(u8) = .empty;
                errdefer replacement.deinit(self.allocator);
                try replacement.appendSlice(self.allocator, &replace_open);
                try replacement.appendSlice(self.allocator, text[pair.open + 1 .. pair.close]);
                try replacement.appendSlice(self.allocator, &replace_close);
                const slice = try replacement.toOwnedSlice(self.allocator);
                try owned.append(self.allocator, slice);
                try edits.append(self.allocator, .{
                    .range = Range.fromPositions(
                        self.editor.model.getPositionAt(pair.open),
                        self.editor.model.getPositionAt(pair.close + 1),
                    ),
                    .text = slice,
                });
            }
        }
        if (edits.items.len == 0) return;
        self.beginUndoGroup();
        defer self.endUndoGroup();
        try self.applyEditBatch(edits.items, .cursor_start);

        self.exitSelectMode();
        if (kind == .replace) {
            try self.setSelections(normalized);
            return;
        }

        std.mem.sortUnstable(helixSelection.Change, changes.items, {}, helixSelection.Change.lessThan);
        var mapper = try helixSelection.OffsetMapper.init(self.allocator, changes.items);
        defer mapper.deinit(self.allocator);
        const updated = try self.allocator.alloc(Selection, normalized.len);
        defer self.allocator.free(updated);
        @memcpy(updated, normalized);
        for (original_ranges.items, found.items) |range, selection_index| {
            const mapped = mapper.mapRange(range);
            updated[selection_index] = try helixSelection.ensureSelectionInvariants(
                self.editor.model,
                self.selectionFromRange(mapped),
            );
        }
        try self.setSelections(updated);
    }

    fn charAt(self: *HelixEngine, position: Position) ?u21 {
        const content = self.editor.model.getLineContent(position.lineNumber) catch return null;
        var mutable = content;
        defer mutable.deinit();
        if (position.column > mutable.items.len) return null;
        const len = std.unicode.utf8ByteSequenceLength(mutable.items[position.column - 1]) catch return null;
        if (position.column - 1 + len > mutable.items.len) return null;
        const codepoint = std.unicode.utf8Decode(mutable.items[position.column - 1 .. position.column - 1 + len]) catch return null;
        return codepoint;
    }

    // ------------------------------------------------------------------
    // Pending state and buffers
    // ------------------------------------------------------------------

    fn takeCount(self: *HelixEngine) usize {
        const count = if (self.count_active) @max(self.count, 1) else 1;
        self.count = 0;
        self.count_active = false;
        return count;
    }

    fn takeOptionalCount(self: *HelixEngine) ?usize {
        if (!self.count_active) return null;
        const count = @max(self.count, 1);
        self.count = 0;
        self.count_active = false;
        return count;
    }

    fn resetPending(self: *HelixEngine) void {
        self.cancelRegisterCopy();
        self.count = 0;
        self.count_active = false;
        self.waiting_register = false;
        self.selected_register = null;
        self.pending_replace = false;
        self.pending_insert_register = false;
        self.pending_find = null;
        self.pending_text_object = null;
        self.surround = null;
    }

    fn cancelTransient(self: *HelixEngine) !void {
        self.prompt_select = false;
        self.minor_select = false;
        self.sticky_view = false;
        self.resetPending();
        self.mode = .normal;
    }
};

fn clearMacroSteps(allocator: Allocator, list: *ArrayList(MacroStep)) void {
    for (list.items) |recorded| {
        if (recorded == .event and recorded.event.key == .text) allocator.free(recorded.event.key.text);
    }
    list.clearRetainingCapacity();
}

fn isCountDigitEvent(event: *const KeyInputEvent, count_was_active: bool) bool {
    const char: ?u21 = switch (event.key) {
        .char => |char| char,
        .text => |text| blk: {
            var view = std.unicode.Utf8View.init(text) catch break :blk null;
            var iterator = view.iterator();
            const first = iterator.nextCodepoint() orelse break :blk null;
            if (iterator.nextCodepoint() != null) break :blk null;
            break :blk first;
        },
        else => null,
    };
    const value = char orelse return false;
    return (value >= '1' and value <= '9') or (value == '0' and count_was_active);
}

fn isMacroStopKey(event: *const KeyInputEvent) bool {
    return switch (event.key) {
        .char => |char| char == 'Q',
        .text => |text| text.len == 1 and text[0] == 'Q',
        else => false,
    };
}

fn isWhitespaceByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn containsUppercase(text: []const u8) bool {
    for (text) |byte| {
        if (std.ascii.isUpper(byte)) return true;
    }
    return false;
}

fn appendRegexEscaped(list_allocator: std.mem.Allocator, buffer: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |byte| {
        switch (byte) {
            '\\', '^', '$', '.', '|', '?', '*', '+', '(', ')', '[', ']', '{', '}' => try buffer.append(list_allocator, '\\'),
            else => {},
        }
        try buffer.append(list_allocator, byte);
    }
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 128;
}

fn wordClassBigAt(text: []const u8, offset: usize) u8 {
    if (offset >= text.len) return 0;
    const byte = text[offset];
    if (isWhitespaceByte(byte)) return 0;
    return 1;
}

fn surroundPair(char: u8) struct { open: u8, close: u8 } {
    return switch (char) {
        '(' => .{ .open = '(', .close = ')' },
        '[' => .{ .open = '[', .close = ']' },
        '{' => .{ .open = '{', .close = '}' },
        '<' => .{ .open = '<', .close = '>' },
        ')' => .{ .open = '(', .close = ')' },
        ']' => .{ .open = '[', .close = ']' },
        '}' => .{ .open = '{', .close = '}' },
        '>' => .{ .open = '<', .close = '>' },
        else => .{ .open = char, .close = char },
    };
}

// Rust char::is_whitespace (Unicode White_Space), used by trim_selections.
fn trimWhitespace(ch: u21) bool {
    return switch (ch) {
        0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

fn isEscaped(line: []const u8, index: usize) bool {
    var backslashes: usize = 0;
    var i = index;
    while (i > 0 and line[i - 1] == '\\') : (i -= 1) backslashes += 1;
    return backslashes % 2 == 1;
}
