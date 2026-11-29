# Helix reference cassettes

Generated in GitHub Actions by the `record-cassettes` workflow from the pinned
`helix/` submodule plus `scripts/oracle/helix/record.patch`. The recording is
not built on developer machines.

Replay with:

```sh
zig build test-oracle-helix
```

The main corpus covers ASCII documents, one or more seeded cursors, and final
`normal` or `insert` mode. Cases store their seed and recorded states as
`buffers` arrays; a single-document case has one buffer. Workbench cases use
`kind: "workbench"` and record several buffers plus the view layout. Each cassette has a `height` (visible text rows,
default 12) and records the viewport as `scroll.top_line`/`scroll.left`. The
replay asserts text, mode, selection count, every raw anchor/head selection,
the cursor set and the scroll position. Cases cover text objects (brackets,
quotes, word/paragraph), surround add/delete/replace, multiple cursors,
scrolling (`Ctrl-d`/`Ctrl-u`, `Ctrl-f`/`Ctrl-b`, `z` view commands) and the
basic edit/motion surface.

Cases with `kind: "workbench"` are multi-buffer/split cases. They seed named
files, replay through the terminal workbench, and assert the active document,
every buffer's text, and the `layout` record: split orientation, spatial
group order, per-group tab order and active tab. They use the same buffer-array
schema as the editor cases and run as part of the full `zig build test` suite
plus the focused `zig build test-window-cassettes` lane. They are recorded by
the same Helix recorder.
