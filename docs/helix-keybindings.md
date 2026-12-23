# Helix keybindings

Enable Helix with **Helix: Enable**. Open **Preferences: Open Keyboard Shortcuts (JSON)** and add these entries to the array in `keybindings.json`. Save the file to apply the overrides.

```json
[
  {
    "key": "o",
    "command": "helix.flip_selections",
    "when": "editorTextFocus && helix.mode == select"
  },
  {
    "key": "escape",
    "command": "runCommands",
    "args": {
      "commands": [
        "helix.collapse_selection",
        "helix.keep_primary_selection",
        "helix.normal_mode"
      ]
    },
    "when": "editorTextFocus && helix.mode == select"
  }
]
```

In Select mode, `o` swaps each selection's anchor and head. Escape collapses the selections to their block cursors, keeps the primary one and enters Normal mode. Removing the overrides restores the default keys.

`helix.mode` is `normal`, `select` or `insert` while Helix is active in an editor. Use `editorTextFocus` to keep shortcuts out of other controls. Matching user bindings take precedence over Helix defaults between commands. Prompts, prefix keys and pending arguments such as the character after `f` retain their own input.

`runCommands` accepts command IDs and objects such as `{"command":"example.command","args":[1,2]}`. An array in a step supplies positional arguments. Wrap an array in another array to pass it as one argument. Steps run in order. A failed command stops the remaining steps.

## Registered Helix commands

Use the `helix.` prefix with each name below. The commands are available while the built-in Helix extension is active. See the [full command checklist](helix-commands.md) for registration status across Helix 25.07.1.

### Modes

`normal_mode`, `select_mode`, `exit_select_mode`, `command_mode`, `insert_mode`, `append_mode`, `insert_at_line_start`, `insert_at_line_end`, `open_below`, `open_above`

### Selection manipulation

`align_selections`, `collapse_selection`, `copy_selection_on_next_line`, `copy_selection_on_prev_line`, `ensure_selections_forward`, `extend_line_below`, `extend_to_line_bounds`, `flip_selections`, `format_selections`, `join_selections`, `join_selections_space`, `keep_primary_selection`, `keep_selections`, `merge_consecutive_selections`, `merge_selections`, `remove_primary_selection`, `remove_selections`, `rotate_selection_contents_backward`, `rotate_selection_contents_forward`, `rotate_selections_backward`, `rotate_selections_forward`, `select_all`, `select_regex`, `shrink_to_line_bounds`, `split_selection`, `split_selection_on_newline`, `toggle_comments`, `trim_selections`

### Selection extension

`extend_char_left`, `extend_char_right`, `extend_line_down`, `extend_line_up`, `extend_next_char`, `extend_next_long_word_end`, `extend_next_long_word_start`, `extend_next_word_end`, `extend_next_word_start`, `extend_prev_char`, `extend_prev_long_word_end`, `extend_prev_long_word_start`, `extend_prev_word_end`, `extend_prev_word_start`, `extend_search_next`, `extend_search_prev`, `extend_till_char`, `extend_till_prev_char`, `extend_to_column`, `extend_to_file_start`, `extend_to_first_nonwhitespace`, `extend_to_last_line`, `extend_to_line_end`, `extend_to_line_start`, `extend_visual_line_down`, `extend_visual_line_up`

### Text objects, brackets and surrounds

`select_textobject_around`, `select_textobject_inner`, `match_brackets`, `surround_add`, `surround_delete`, `surround_replace`

### Movement

`move_char_left`, `move_char_right`, `move_visual_line_down`, `move_visual_line_up`, `move_next_word_start`, `move_prev_word_start`, `move_next_word_end`, `move_next_long_word_start`, `move_prev_long_word_start`, `move_next_long_word_end`, `move_line_up`, `move_line_down`

### Navigation

`goto_file_start`, `goto_last_line`, `goto_line_start`, `goto_line_end`, `goto_first_nonwhitespace`, `goto_line`, `goto_column`, `goto_window_top`, `goto_window_center`, `goto_window_bottom`, `goto_last_modification`

Counts work with personal bindings. For example, if you bind `b` to `helix.goto_column` in Normal mode, `3b` moves to column 3.

### Scrolling and view alignment

`page_up`, `page_down`, `page_cursor_half_up`, `page_cursor_half_down`, `align_view_top`, `align_view_center`, `align_view_bottom`, `scroll_up`, `scroll_down`

### Find and search

`find_next_char`, `find_prev_char`, `find_till_char`, `till_prev_char`, `search`, `rsearch`, `search_next`, `search_prev`, `search_selection`, `search_selection_detect_word_boundaries`, `repeat_last_motion`

Character finds wait for the next character. Search opens a prompt for the pattern.

### Editing and registers

`delete_selection`, `delete_selection_noyank`, `change_selection`, `change_selection_noyank`, `yank`, `paste_after`, `paste_before`, `replace_with_yanked`, `replace`, `add_newline_above`, `add_newline_below`, `increment`, `decrement`, `select_register`

`replace` waits for the replacement character. The `_noyank` commands preserve the current register.

### Insert mode editing

`smart_tab`, `insert_newline`, `delete_char_backward`, `delete_char_forward`, `delete_word_backward`, `delete_word_forward`, `kill_to_line_start`, `kill_to_line_end`, `insert_register`

Use `editorTextFocus && helix.mode == insert` for these bindings. Register insertion waits for the register name. Smart Tab uses the editor’s Tab action after text because syntax-tree movement is unavailable.

### Case, indentation and undo history

`switch_case`, `switch_to_lowercase`, `switch_to_uppercase`, `indent`, `unindent`, `undo`, `redo`

### Symbols and diagnostics

`goto_definition`, `goto_declaration`, `goto_type_definition`, `goto_reference`, `goto_implementation`, `goto_next_diag`, `goto_prev_diag`

These commands call Minecode’s editor actions. Results depend on the active language provider and available diagnostics.
