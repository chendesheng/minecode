# Helix command checklist

Minecode registers **150 of 305** static commands from [Helix 25.07.1](https://github.com/helix-editor/helix/blob/a05c151bb6e8e9c65ec390b0ae2afe7a5efd619b/helix-term/src/commands.rs#L300-L606).

A checked command is available in [keybindings.json](helix-keybindings.md) while Helix is active. Prefix the name with `helix.`, as in `helix.flip_selections`. An unchecked command may still work through a default key.

When updating this list, compare the [Helix command enum](../src/vs/editor/contrib/helix/browser/helixEngine.zig) with the [extension registration](../src/extensions/helix/src/helixExtension.zig).

## Modes and insert entry

- [x] `insert_mode`
- [x] `append_mode`
- [x] `command_mode`
- [x] `insert_at_line_start`
- [x] `insert_at_line_end`
- [x] `open_below`
- [x] `open_above`
- [x] `normal_mode`
- [x] `select_mode`
- [x] `exit_select_mode`

## Selection manipulation

- [x] `copy_selection_on_next_line`
- [x] `copy_selection_on_prev_line`
- [x] `select_all`
- [x] `select_regex`
- [x] `split_selection`
- [x] `split_selection_on_newline`
- [x] `merge_selections`
- [x] `merge_consecutive_selections`
- [x] `collapse_selection`
- [x] `flip_selections`
- [x] `ensure_selections_forward`
- [x] `trim_selections`
- [x] `keep_selections`
- [x] `remove_selections`
- [x] `align_selections`
- [x] `keep_primary_selection`
- [x] `remove_primary_selection`
- [x] `rotate_selections_forward`
- [x] `rotate_selections_backward`
- [x] `rotate_selection_contents_forward`
- [x] `rotate_selection_contents_backward`
- [ ] `reverse_selection_contents`
- [ ] `rotate_selections_first`
- [ ] `rotate_selections_last`

## Line selection

- [ ] `extend_line`
- [x] `extend_line_below`
- [ ] `extend_line_above`
- [ ] `select_line_above`
- [ ] `select_line_below`
- [x] `extend_to_line_bounds`
- [x] `shrink_to_line_bounds`

## Selection extension and character search

- [x] `extend_char_left`
- [x] `extend_char_right`
- [x] `extend_line_up`
- [x] `extend_line_down`
- [x] `extend_visual_line_up`
- [x] `extend_visual_line_down`
- [x] `extend_next_word_start`
- [x] `extend_prev_word_start`
- [x] `extend_next_word_end`
- [x] `extend_prev_word_end`
- [x] `extend_next_long_word_start`
- [x] `extend_prev_long_word_start`
- [x] `extend_next_long_word_end`
- [x] `extend_prev_long_word_end`
- [ ] `extend_next_sub_word_start`
- [ ] `extend_prev_sub_word_start`
- [ ] `extend_next_sub_word_end`
- [ ] `extend_prev_sub_word_end`
- [x] `extend_till_char`
- [x] `extend_next_char`
- [x] `extend_till_prev_char`
- [x] `extend_prev_char`
- [x] `extend_to_file_start`
- [ ] `extend_to_file_end`
- [x] `extend_to_last_line`
- [x] `extend_to_column`
- [x] `extend_to_line_start`
- [x] `extend_to_first_nonwhitespace`
- [x] `extend_to_line_end`
- [ ] `extend_to_line_end_newline`
- [ ] `extend_to_word`

## Syntax tree selection and parent movement

- [ ] `move_parent_node_end`
- [ ] `move_parent_node_start`
- [ ] `extend_parent_node_end`
- [ ] `extend_parent_node_start`
- [ ] `expand_selection`
- [ ] `shrink_selection`
- [ ] `select_next_sibling`
- [ ] `select_prev_sibling`
- [ ] `select_all_siblings`
- [ ] `select_all_children`

## Text objects, brackets and surrounds

- [x] `match_brackets`
- [x] `surround_add`
- [x] `surround_replace`
- [x] `surround_delete`
- [x] `select_textobject_around`
- [x] `select_textobject_inner`

## Movement and character search

- [x] `move_char_left`
- [x] `move_char_right`
- [x] `move_line_up`
- [x] `move_line_down`
- [x] `move_visual_line_up`
- [x] `move_visual_line_down`
- [x] `move_next_word_start`
- [x] `move_prev_word_start`
- [x] `move_next_word_end`
- [ ] `move_prev_word_end`
- [x] `move_next_long_word_start`
- [x] `move_prev_long_word_start`
- [x] `move_next_long_word_end`
- [ ] `move_prev_long_word_end`
- [ ] `move_next_sub_word_start`
- [ ] `move_prev_sub_word_start`
- [ ] `move_next_sub_word_end`
- [ ] `move_prev_sub_word_end`
- [x] `find_till_char`
- [x] `find_next_char`
- [x] `till_prev_char`
- [x] `find_prev_char`
- [x] `repeat_last_motion`
- [ ] `goto_word`

## Search

- [x] `search`
- [x] `rsearch`
- [x] `search_next`
- [x] `search_prev`
- [x] `extend_search_next`
- [x] `extend_search_prev`
- [x] `search_selection`
- [x] `search_selection_detect_word_boundaries`
- [ ] `make_search_word_bounded`
- [ ] `global_search`

## File, line and buffer navigation

- [x] `goto_file_start`
- [ ] `goto_file_end`
- [ ] `goto_file`
- [ ] `goto_file_hsplit`
- [ ] `goto_file_vsplit`
- [x] `goto_window_top`
- [x] `goto_window_center`
- [x] `goto_window_bottom`
- [ ] `goto_last_accessed_file`
- [ ] `goto_last_modified_file`
- [x] `goto_last_modification`
- [x] `goto_line`
- [x] `goto_last_line`
- [x] `goto_line_start`
- [x] `goto_line_end`
- [x] `goto_column`
- [ ] `goto_next_buffer`
- [ ] `goto_previous_buffer`
- [ ] `goto_line_end_newline`
- [x] `goto_first_nonwhitespace`

## Structural navigation

- [ ] `goto_next_function`
- [ ] `goto_prev_function`
- [ ] `goto_next_class`
- [ ] `goto_prev_class`
- [ ] `goto_next_parameter`
- [ ] `goto_prev_parameter`
- [ ] `goto_next_comment`
- [ ] `goto_prev_comment`
- [ ] `goto_next_test`
- [ ] `goto_prev_test`
- [ ] `goto_next_entry`
- [ ] `goto_prev_entry`
- [ ] `goto_next_paragraph`
- [ ] `goto_prev_paragraph`

## Jump history

- [ ] `jump_forward`
- [ ] `jump_backward`
- [ ] `save_selection`

## Paging, scrolling and view alignment

- [x] `page_up`
- [x] `page_down`
- [ ] `half_page_up`
- [ ] `half_page_down`
- [ ] `page_cursor_up`
- [ ] `page_cursor_down`
- [x] `page_cursor_half_up`
- [x] `page_cursor_half_down`
- [ ] `align_view_middle`
- [x] `align_view_top`
- [x] `align_view_center`
- [x] `align_view_bottom`
- [x] `scroll_up`
- [x] `scroll_down`

## Windows and splits

- [ ] `jump_view_right`
- [ ] `jump_view_left`
- [ ] `jump_view_up`
- [ ] `jump_view_down`
- [ ] `swap_view_right`
- [ ] `swap_view_left`
- [ ] `swap_view_up`
- [ ] `swap_view_down`
- [ ] `transpose_view`
- [ ] `rotate_view`
- [ ] `rotate_view_reverse`
- [ ] `hsplit`
- [ ] `hsplit_new`
- [ ] `vsplit`
- [ ] `vsplit_new`
- [ ] `wclose`
- [ ] `wonly`

## Editing and case conversion

- [x] `replace`
- [x] `switch_case`
- [x] `switch_to_uppercase`
- [x] `switch_to_lowercase`
- [x] `delete_selection`
- [x] `delete_selection_noyank`
- [x] `change_selection`
- [x] `change_selection_noyank`
- [x] `add_newline_above`
- [x] `add_newline_below`
- [x] `increment`
- [x] `decrement`

## Insert mode editing and tab stops

- [x] `smart_tab`
- [ ] `insert_tab`
- [x] `insert_newline`
- [x] `delete_char_backward`
- [x] `delete_char_forward`
- [x] `delete_word_backward`
- [x] `delete_word_forward`
- [x] `kill_to_line_start`
- [x] `kill_to_line_end`
- [ ] `goto_next_tabstop`
- [ ] `goto_prev_tabstop`

## Formatting, joining and comments

- [x] `indent`
- [x] `unindent`
- [x] `format_selections`
- [x] `join_selections`
- [x] `join_selections_space`
- [x] `toggle_comments`
- [ ] `toggle_line_comments`
- [ ] `toggle_block_comments`

## Undo and redo

- [x] `undo`
- [x] `redo`
- [ ] `earlier`
- [ ] `later`
- [ ] `commit_undo_checkpoint`

## Registers, clipboard and pasting

- [x] `yank`
- [ ] `yank_to_clipboard`
- [ ] `yank_to_primary_clipboard`
- [ ] `yank_joined`
- [ ] `yank_joined_to_clipboard`
- [ ] `yank_main_selection_to_clipboard`
- [ ] `yank_joined_to_primary_clipboard`
- [ ] `yank_main_selection_to_primary_clipboard`
- [x] `replace_with_yanked`
- [ ] `replace_selections_with_clipboard`
- [ ] `replace_selections_with_primary_clipboard`
- [x] `paste_after`
- [x] `paste_before`
- [ ] `paste_clipboard_after`
- [ ] `paste_clipboard_before`
- [ ] `paste_primary_clipboard_after`
- [ ] `paste_primary_clipboard_before`
- [x] `select_register`
- [x] `insert_register`
- [ ] `copy_between_registers`

## Pickers, file explorers and command palette

- [ ] `file_picker`
- [ ] `file_picker_in_current_buffer_directory`
- [ ] `file_picker_in_current_directory`
- [ ] `file_explorer`
- [ ] `file_explorer_in_current_buffer_directory`
- [ ] `file_explorer_in_current_directory`
- [ ] `buffer_picker`
- [ ] `jumplist_picker`
- [ ] `symbol_picker`
- [ ] `changed_file_picker`
- [ ] `workspace_symbol_picker`
- [ ] `diagnostics_picker`
- [ ] `workspace_diagnostics_picker`
- [ ] `last_picker`
- [ ] `command_palette`

## Language services and symbol navigation

- [ ] `code_action`
- [ ] `select_references_to_symbol_under_cursor`
- [x] `goto_definition`
- [x] `goto_declaration`
- [x] `goto_type_definition`
- [x] `goto_implementation`
- [x] `goto_reference`
- [ ] `signature_help`
- [ ] `completion`
- [ ] `hover`
- [ ] `rename_symbol`

## Diagnostics and changes

- [ ] `goto_first_diag`
- [ ] `goto_last_diag`
- [x] `goto_next_diag`
- [x] `goto_prev_diag`
- [ ] `goto_next_change`
- [ ] `goto_prev_change`
- [ ] `goto_first_change`
- [ ] `goto_last_change`

## Shell and suspension

- [ ] `shell_pipe`
- [ ] `shell_pipe_to`
- [ ] `shell_insert_output`
- [ ] `shell_append_output`
- [ ] `shell_keep_pipe`
- [ ] `suspend`

## Macros and no-op

- [ ] `record_macro`
- [ ] `replay_macro`
- [ ] `no_op`

## Debugging

- [ ] `dap_launch`
- [ ] `dap_restart`
- [ ] `dap_toggle_breakpoint`
- [ ] `dap_continue`
- [ ] `dap_pause`
- [ ] `dap_step_in`
- [ ] `dap_step_out`
- [ ] `dap_next`
- [ ] `dap_variables`
- [ ] `dap_terminate`
- [ ] `dap_edit_condition`
- [ ] `dap_edit_log`
- [ ] `dap_switch_thread`
- [ ] `dap_switch_stack_frame`
- [ ] `dap_enable_exceptions`
- [ ] `dap_disable_exceptions`
