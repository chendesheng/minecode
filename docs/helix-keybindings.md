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

`helix.mode` is `normal`, `select` or `insert` while Helix is active in an editor. The built-in Vim extension exposes `vim.mode` the same way. Use `editorTextFocus` to keep shortcuts out of other controls.

### Wildcard keybindings

Helix and Vim register built-in extension keybindings with the Minecode-only wildcard key string `<any>`:

```json
{
  "key": "<any>",
  "command": "helix.key",
  "when": "editorTextFocus"
}
```

`<any>` is a single, modifierless chord. It matches any decoded key event that reaches the editor input pipeline, including modified keys and literal characters. `"*"` is not a wildcard: it remains a literal star key (for example Helix search-selection and Vim search-word), and the original key event is delivered to the wildcard command.

Resolution order stays core-owned: focused widgets and editor contributions run first, concrete user, manifest and extension keybindings resolve before wildcard rules, and wildcard rules resolve before editor default typing. Among wildcard rules, user additions and removals follow normal keybinding precedence and `when` clauses still apply. Helix/Vim prefixes and prompts such as `g`, the character after `f` or a search prompt temporarily own the next key. Both engines currently register the wildcard for all editor modes, including insert/replace, so their insert sessions and dot repeat keep their existing key-level bookkeeping; core keybindings and contributions still resolve first, and the engine forwards unclaimed insert keys into the editor input pipeline. `<any>` is not upstream VS Code `contributes.keybindings` syntax.

`runCommands` accepts command IDs and objects such as `{"command":"example.command","args":[1,2]}`. An array in a step supplies positional arguments. Wrap an array in another array to pass it as one argument. Steps run in order. A failed command stops the remaining steps.

## Registered Helix commands

Use the `helix.` prefix with each name below. The commands are available while the built-in Helix extension is active. See the [full command checklist](helix-commands.md) for registration status across Helix 25.07.1.

### Modes

`normal_mode`, `select_mode`, `exit_select_mode`, `command_mode`, `insert_mode`, `append_mode`, `insert_at_line_start`, `insert_at_line_end`, `open_below`, `open_above`, `suspend`, `no_op`

### Selection manipulation

`align_selections`, `collapse_selection`, `copy_selection_on_next_line`, `copy_selection_on_prev_line`, `ensure_selections_forward`, `extend_line_below`, `extend_line`, `extend_line_above`, `select_line_above`, `select_line_below`, `expand_selection`, `shrink_selection`, `extend_to_line_bounds`, `flip_selections`, `format_selections`, `join_selections`, `join_selections_space`, `keep_primary_selection`, `keep_selections`, `merge_consecutive_selections`, `merge_selections`, `remove_primary_selection`, `remove_selections`, `rotate_selection_contents_backward`, `rotate_selection_contents_forward`, `rotate_selections_backward`, `rotate_selections_forward`, `rotate_selections_first`, `rotate_selections_last`, `reverse_selection_contents`, `select_all`, `select_regex`, `shrink_to_line_bounds`, `split_selection`, `split_selection_on_newline`, `toggle_comments`, `toggle_line_comments`, `toggle_block_comments`, `trim_selections`

Use `extend_line` to grow in the primary selection’s direction. The `select_line_above` and `select_line_below` commands move the head and can shrink or reverse a selection.

### Structural navigation

These commands use language providers only. If a provider is missing or returns no matching range, Helix keeps the selection and shows a status message. Editing, moving the cursor, switching editors or pressing another Helix key cancels a pending request. Wait for the result before issuing a dependent command. In a `runCommands` sequence, put a structural command last because the sequence does not wait for language server replies.

| Default keys | Commands | Provider data |
| --- | --- | --- |
| `[f`, `]f` | `goto_prev_function`, `goto_next_function` | Function, method or constructor symbols |
| `[t`, `]t` | `goto_prev_class`, `goto_next_class` | Class, struct, interface or enum symbols |
| `[e`, `]e` | `goto_prev_entry`, `goto_next_entry` | Property, field, key or enum member symbols |
| `[T`, `]T` | `goto_prev_test`, `goto_next_test` | Symbols with the exact detail `test`. This is a Minecode convention since the protocol has no test symbol kind. |
| `[a`, `]a` | `goto_prev_parameter`, `goto_next_parameter` | Semantic tokens of type `parameter` |
| `[c`, `]c` | `goto_prev_comment`, `goto_next_comment` | Semantic tokens of type `comment` |
| Alt+p, Alt+n | `select_prev_sibling`, `select_next_sibling` | Adjacent document symbols |
| Alt+a, Alt+Shift+i | `select_all_siblings`, `select_all_children` | Document symbol hierarchy |
| Alt+b, Alt+e | `move_parent_node_start`, `move_parent_node_end` | Start or exclusive end of an enclosing selection range |
| Alt+b, Alt+e in Select mode | `extend_parent_node_start`, `extend_parent_node_end` | Same boundaries with the selection anchor preserved |
| Alt+o, Alt+i | `expand_selection`, `shrink_selection` | Selection ranges and the previous selection saved by each expansion |

Symbol motions select the complete outline range. Semantic motions select one token, which can be part of a multiline comment. For example, `maf` selects the enclosing function and `mia` selects a parameter token. The outline's name range does not describe the function body, so `mif` reports that the inner range is unavailable. Structural commands never synthesize word or bracket ranges.

### Selection extension

`extend_char_left`, `extend_char_right`, `extend_line_down`, `extend_line_up`, `extend_next_char`, `extend_next_long_word_end`, `extend_next_long_word_start`, `extend_next_word_end`, `extend_next_word_start`, `extend_prev_char`, `extend_prev_long_word_end`, `extend_prev_long_word_start`, `extend_prev_word_end`, `extend_prev_word_start`, `extend_next_sub_word_start`, `extend_next_sub_word_end`, `extend_prev_sub_word_start`, `extend_prev_sub_word_end`, `extend_search_next`, `extend_search_prev`, `extend_till_char`, `extend_till_prev_char`, `extend_to_column`, `extend_to_file_start`, `extend_to_first_nonwhitespace`, `extend_to_last_line`, `extend_to_line_end`, `extend_to_line_end_newline`, `extend_to_file_end`, `extend_to_line_start`, `extend_visual_line_down`, `extend_visual_line_up`, `extend_to_word`

In Select mode, press `g w` and type a two-character word hint to extend the selection to the indicated word.

### Text objects, brackets and surrounds

`select_textobject_around`, `select_textobject_inner`, `match_brackets`, `surround_add`, `surround_delete`, `surround_replace`

### Movement

`move_char_left`, `move_char_right`, `move_visual_line_down`, `move_visual_line_up`, `move_next_word_start`, `move_prev_word_start`, `move_next_word_end`, `move_prev_word_end`, `move_next_sub_word_start`, `move_next_sub_word_end`, `move_prev_sub_word_start`, `move_prev_sub_word_end`, `move_next_long_word_start`, `move_prev_long_word_start`, `move_next_long_word_end`, `move_prev_long_word_end`, `move_line_up`, `move_line_down`

Subword motions recognize case changes and underscore runs. Paragraph motions treat a line containing spaces as part of a paragraph.

### Navigation

`goto_file_start`, `goto_file_end`, `goto_word`, `goto_next_paragraph`, `goto_prev_paragraph`, `goto_last_line`, `goto_line_start`, `goto_line_end`, `goto_line_end_newline`, `goto_first_nonwhitespace`, `goto_line`, `goto_column`, `goto_window_top`, `goto_window_center`, `goto_window_bottom`, `goto_last_modification`

Counts work with personal bindings. For example, if you bind `b` to `helix.goto_column` in Normal mode, `3b` moves to column 3.

### Files, buffers and jump history

`goto_next_buffer`, `goto_previous_buffer`, `goto_file`, `goto_file_hsplit`, `goto_file_vsplit`, `jump_forward`, `jump_backward`, `save_selection`, `goto_last_accessed_file`, `goto_last_modified_file`

Buffers use editor tabs. In the active editor group, `g a` switches to the previous tab and `g m` switches to the most recently edited other tab. Jumps and saved positions use Minecode’s navigation history, which groups consecutive stops on the same line.

### Windows, pickers and search

`jump_view_left`, `jump_view_right`, `jump_view_up`, `jump_view_down`, `hsplit`, `vsplit`, `rotate_view`, `wclose`, `swap_view_left`, `swap_view_right`, `swap_view_up`, `swap_view_down`, `rotate_view_reverse`, `hsplit_new`, `vsplit_new`, `wonly`, `transpose_view`

`global_search`, `file_picker`, `file_explorer`, `command_palette`, `buffer_picker`, `jumplist_picker`, `changed_file_picker`, `last_picker`

`file_picker_in_current_buffer_directory`, `file_picker_in_current_directory`, `file_explorer_in_current_buffer_directory`, `file_explorer_in_current_directory`

These commands use Minecode’s editor groups, Quick Open, Explorer, command palette and workspace search. Horizontal splits open below and vertical splits open to the right. The new-buffer variants open an untitled editor. The swap commands use Move Editor Group in the requested direction. `wonly` joins the groups and keeps their tabs open. `Space w t` flips the orientation of the split containing the active group.

- `Space b` lists open buffers, `Space j` lists jump locations and `Space g` lists changes from source control providers.
- `Space F` searches recursively from the working directory. `Space E` browses the current file’s directory one level at a time. Bind the other two directory variants by command ID. Minecode uses the last active workspace root as the working directory, or the process directory when there is no workspace.
- `Space '` reopens the last picker. The directory, buffer, jump, changed-file and document diagnostics pickers remember the filter. Built-in workbench actions reopen with their own state.

### Scrolling and view alignment

`page_up`, `page_down`, `half_page_up`, `half_page_down`, `page_cursor_up`, `page_cursor_down`, `page_cursor_half_up`, `page_cursor_half_down`, `align_view_top`, `align_view_center`, `align_view_middle`, `align_view_bottom`, `scroll_up`, `scroll_down`

Half-page scrolling moves the cursor only when needed to keep it visible. Page cursor commands move it with the viewport. Middle alignment centers horizontally when wrapping is off.

### Find and search

`find_next_char`, `find_prev_char`, `find_till_char`, `till_prev_char`, `search`, `rsearch`, `search_next`, `search_prev`, `search_selection`, `search_selection_detect_word_boundaries`, `make_search_word_bounded`, `repeat_last_motion`

Character finds wait for the next character. Search opens a prompt for the pattern. `make_search_word_bounded` adds missing word boundaries to the active pattern or a selected register.

### Editing and registers

`delete_selection`, `delete_selection_noyank`, `change_selection`, `change_selection_noyank`, `yank`, `paste_after`, `paste_before`, `replace_with_yanked`, `replace`, `add_newline_above`, `add_newline_below`, `increment`, `decrement`, `select_register`, `copy_between_registers`, `record_macro`, `replay_macro`

`replace` waits for the replacement character. The `_noyank` commands preserve the current register.

For `copy_between_registers`, type the source register followed by the destination. Escape cancels the copy.

Macros record physical keys and named Helix commands. Use the default macro or select a register from a through z before recording and replaying.

### Shell commands

Type the command at the prompt and press Enter to run it. Escape cancels the prompt. The pipe commands send each selection separately to standard input in document order. Selected text is never interpolated into the command.

| Key | Command | Effect |
| --- | --- | --- |
| `\|` | `shell_pipe` | Replace each selection with its command output. |
| `Alt+\|` | `shell_pipe_to` | Send each selection to the command and ignore its output. |
| `!` | `shell_insert_output` | Run once and insert the output before each selection. |
| `Alt+!` | `shell_append_output` | Run once and append the output after each selection. |
| `$` | `shell_keep_pipe` | Keep selections for which the command exits with status zero. If none match, keep the original selections and report the error. |

For example, on Unix, select several lines together, press `|`, type `sort` and press Enter. A single undo restores the original text.

Minecode runs noninteractive commands in the working directory using `/bin/sh -c` on Unix and `cmd.exe /D /S /C` on Windows. There is no shell completion. For output edits, standard error takes priority over standard output. Minecode requires UTF-8 output and leaves the buffer unchanged on a nonzero exit, even when the command wrote to standard error. Undo only affects editor changes. Only run commands you trust.

### Clipboard and joined yanks

`yank_to_clipboard`, `yank_to_primary_clipboard`, `yank_joined`, `yank_joined_to_clipboard`, `yank_joined_to_primary_clipboard`, `yank_main_selection_to_clipboard`, `yank_main_selection_to_primary_clipboard`, `replace_selections_with_clipboard`, `replace_selections_with_primary_clipboard`, `paste_clipboard_after`, `paste_clipboard_before`, `paste_primary_clipboard_after`, `paste_primary_clipboard_before`

Both system registers (`+` and `*`) share the terminal clipboard. A regular yank keeps separate fragments for a matching multi-selection paste. A joined yank stores one string separated by line endings. A main-selection yank copies only the primary selection.

### Insert mode editing

`smart_tab`, `insert_tab`, `commit_undo_checkpoint`, `insert_newline`, `delete_char_backward`, `delete_char_forward`, `delete_word_backward`, `delete_word_forward`, `kill_to_line_start`, `kill_to_line_end`, `insert_register`, `goto_next_tabstop`, `goto_prev_tabstop`

Use `editorTextFocus && helix.mode == insert` for these bindings. Register insertion waits for the register name. `insert_tab` inserts one indentation unit. `commit_undo_checkpoint` starts a new undo group without leaving Insert mode. Smart Tab accepts suggestions, inserts a tab after indentation, advances active snippet placeholders, or moves to the end of the enclosing selection range after text.

### Case, indentation and undo history

`switch_case`, `switch_to_lowercase`, `switch_to_uppercase`, `indent`, `unindent`, `undo`, `redo`, `earlier`, `later`

Minecode has linear edit history. `earlier` and `later` move through its undo and redo steps, including counts.

### Language services, symbols and diagnostics

`goto_definition`, `goto_declaration`, `goto_type_definition`, `goto_reference`, `goto_implementation`, `goto_next_diag`, `goto_prev_diag`, `goto_first_diag`, `goto_last_diag`, `diagnostics_picker`, `workspace_diagnostics_picker`, `select_references_to_symbol_under_cursor`, `hover`, `completion`, `signature_help`, `rename_symbol`, `code_action`, `symbol_picker`, `workspace_symbol_picker`

First and last diagnostic select the marker range in the current file. `Space d` lists diagnostics from the current document. The workspace picker opens Problems. `Space h` selects document highlights from the language provider and makes the occurrence under the cursor primary. Without provider results it leaves the selections unchanged. Results depend on the active language provider and available diagnostics.

### Source control changes

`goto_first_change`, `goto_last_change`, `goto_next_change`, `goto_prev_change`

These commands select changes from the editor’s visible Quick Diff providers. Next and previous accept a count and stop at the ends of the file. Deletions use the position where the removed lines used to start.
