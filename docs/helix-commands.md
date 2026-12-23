# Helix command checklist

Minecode registers **289 of 305** static commands from [Helix 25.07.1](https://github.com/helix-editor/helix/blob/a05c151bb6e8e9c65ec390b0ae2afe7a5efd619b/helix-term/src/commands.rs#L300-L606).

A checked command is available in [keybindings.json](helix-keybindings.md) while Helix is active. Prefix the name with `helix.`, as in `helix.flip_selections`. The 16 unchecked commands are debugger commands.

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
- [x] `reverse_selection_contents`
- [x] `rotate_selections_first`
- [x] `rotate_selections_last`

## Line selection

- [x] `extend_line`
- [x] `extend_line_below`
- [x] `extend_line_above`
- [x] `select_line_above`
- [x] `select_line_below`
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
- [x] `extend_next_sub_word_start`
- [x] `extend_prev_sub_word_start`
- [x] `extend_next_sub_word_end`
- [x] `extend_prev_sub_word_end`
- [x] `extend_till_char`
- [x] `extend_next_char`
- [x] `extend_till_prev_char`
- [x] `extend_prev_char`
- [x] `extend_to_file_start`
- [x] `extend_to_file_end`
- [x] `extend_to_last_line`
- [x] `extend_to_column`
- [x] `extend_to_line_start`
- [x] `extend_to_first_nonwhitespace`
- [x] `extend_to_line_end`
- [x] `extend_to_line_end_newline`
- [x] `extend_to_word`

## Structural selection and parent movement

These commands require [language provider data](helix-keybindings.md#structural-navigation).

- [x] `move_parent_node_end`
- [x] `move_parent_node_start`
- [x] `extend_parent_node_end`
- [x] `extend_parent_node_start`
- [x] `expand_selection`
- [x] `shrink_selection`
- [x] `select_next_sibling`
- [x] `select_prev_sibling`
- [x] `select_all_siblings`
- [x] `select_all_children`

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
- [x] `move_prev_word_end`
- [x] `move_next_long_word_start`
- [x] `move_prev_long_word_start`
- [x] `move_next_long_word_end`
- [x] `move_prev_long_word_end`
- [x] `move_next_sub_word_start`
- [x] `move_prev_sub_word_start`
- [x] `move_next_sub_word_end`
- [x] `move_prev_sub_word_end`
- [x] `find_till_char`
- [x] `find_next_char`
- [x] `till_prev_char`
- [x] `find_prev_char`
- [x] `repeat_last_motion`
- [x] `goto_word`

## Search

- [x] `search`
- [x] `rsearch`
- [x] `search_next`
- [x] `search_prev`
- [x] `extend_search_next`
- [x] `extend_search_prev`
- [x] `search_selection`
- [x] `search_selection_detect_word_boundaries`
- [x] `make_search_word_bounded`
- [x] `global_search`

## File, line and buffer navigation

- [x] `goto_file_start`
- [x] `goto_file_end`
- [x] `goto_file`
- [x] `goto_file_hsplit`
- [x] `goto_file_vsplit`
- [x] `goto_window_top`
- [x] `goto_window_center`
- [x] `goto_window_bottom`
- [x] `goto_last_accessed_file`
- [x] `goto_last_modified_file`
- [x] `goto_last_modification`
- [x] `goto_line`
- [x] `goto_last_line`
- [x] `goto_line_start`
- [x] `goto_line_end`
- [x] `goto_column`
- [x] `goto_next_buffer`
- [x] `goto_previous_buffer`
- [x] `goto_line_end_newline`
- [x] `goto_first_nonwhitespace`

## Structural navigation

- [x] `goto_next_function`
- [x] `goto_prev_function`
- [x] `goto_next_class`
- [x] `goto_prev_class`
- [x] `goto_next_parameter`
- [x] `goto_prev_parameter`
- [x] `goto_next_comment`
- [x] `goto_prev_comment`
- [x] `goto_next_test`
- [x] `goto_prev_test`
- [x] `goto_next_entry`
- [x] `goto_prev_entry`
- [x] `goto_next_paragraph`
- [x] `goto_prev_paragraph`

## Jump history

- [x] `jump_forward`
- [x] `jump_backward`
- [x] `save_selection`

## Paging, scrolling and view alignment

- [x] `page_up`
- [x] `page_down`
- [x] `half_page_up`
- [x] `half_page_down`
- [x] `page_cursor_up`
- [x] `page_cursor_down`
- [x] `page_cursor_half_up`
- [x] `page_cursor_half_down`
- [x] `align_view_middle`
- [x] `align_view_top`
- [x] `align_view_center`
- [x] `align_view_bottom`
- [x] `scroll_up`
- [x] `scroll_down`

## Windows and splits

- [x] `jump_view_right`
- [x] `jump_view_left`
- [x] `jump_view_up`
- [x] `jump_view_down`
- [x] `swap_view_right`
- [x] `swap_view_left`
- [x] `swap_view_up`
- [x] `swap_view_down`
- [x] `transpose_view`
- [x] `rotate_view`
- [x] `rotate_view_reverse`
- [x] `hsplit`
- [x] `hsplit_new`
- [x] `vsplit`
- [x] `vsplit_new`
- [x] `wclose`
- [x] `wonly`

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
- [x] `insert_tab`
- [x] `insert_newline`
- [x] `delete_char_backward`
- [x] `delete_char_forward`
- [x] `delete_word_backward`
- [x] `delete_word_forward`
- [x] `kill_to_line_start`
- [x] `kill_to_line_end`
- [x] `goto_next_tabstop`
- [x] `goto_prev_tabstop`

## Formatting, joining and comments

- [x] `indent`
- [x] `unindent`
- [x] `format_selections`
- [x] `join_selections`
- [x] `join_selections_space`
- [x] `toggle_comments`
- [x] `toggle_line_comments`
- [x] `toggle_block_comments`

## Undo and redo

- [x] `undo`
- [x] `redo`
- [x] `earlier`
- [x] `later`
- [x] `commit_undo_checkpoint`

## Registers, clipboard and pasting

- [x] `yank`
- [x] `yank_to_clipboard`
- [x] `yank_to_primary_clipboard`
- [x] `yank_joined`
- [x] `yank_joined_to_clipboard`
- [x] `yank_main_selection_to_clipboard`
- [x] `yank_joined_to_primary_clipboard`
- [x] `yank_main_selection_to_primary_clipboard`
- [x] `replace_with_yanked`
- [x] `replace_selections_with_clipboard`
- [x] `replace_selections_with_primary_clipboard`
- [x] `paste_after`
- [x] `paste_before`
- [x] `paste_clipboard_after`
- [x] `paste_clipboard_before`
- [x] `paste_primary_clipboard_after`
- [x] `paste_primary_clipboard_before`
- [x] `select_register`
- [x] `insert_register`
- [x] `copy_between_registers`

## Pickers, file explorers and command palette

- [x] `file_picker`
- [x] `file_picker_in_current_buffer_directory`
- [x] `file_picker_in_current_directory`
- [x] `file_explorer`
- [x] `file_explorer_in_current_buffer_directory`
- [x] `file_explorer_in_current_directory`
- [x] `buffer_picker`
- [x] `jumplist_picker`
- [x] `symbol_picker`
- [x] `changed_file_picker`
- [x] `workspace_symbol_picker`
- [x] `diagnostics_picker`
- [x] `workspace_diagnostics_picker`
- [x] `last_picker`
- [x] `command_palette`

## Language services and symbol navigation

- [x] `code_action`
- [x] `select_references_to_symbol_under_cursor`
- [x] `goto_definition`
- [x] `goto_declaration`
- [x] `goto_type_definition`
- [x] `goto_implementation`
- [x] `goto_reference`
- [x] `signature_help`
- [x] `completion`
- [x] `hover`
- [x] `rename_symbol`

## Diagnostics and changes

- [x] `goto_first_diag`
- [x] `goto_last_diag`
- [x] `goto_next_diag`
- [x] `goto_prev_diag`
- [x] `goto_next_change`
- [x] `goto_prev_change`
- [x] `goto_first_change`
- [x] `goto_last_change`

## Shell and suspension

- [x] `shell_pipe`
- [x] `shell_pipe_to`
- [x] `shell_insert_output`
- [x] `shell_append_output`
- [x] `shell_keep_pipe`
- [x] `suspend`

## Macros and no-op

- [x] `record_macro`
- [x] `replay_macro`
- [x] `no_op`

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
