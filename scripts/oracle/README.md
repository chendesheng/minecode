# Reference cassette recordings

The native Vim and Helix engines are replayed against recordings made from
reference editors. The recordings are committed JSON; replay needs no
reference binary and runs in `zig build test`.

## Vim lane (Neovim)

Recorded locally from Neovim over `--embed`:

```sh
scripts/oracle/setup.sh
scripts/oracle/.venv/bin/python scripts/oracle/record_nvim.py --all
scripts/oracle/.venv/bin/python scripts/oracle/record_nvim.py --check --all
```

`setup.sh` creates a developer-only virtualenv and installs `pynvim`; it does
not install or build Helix. Use `--nvim <path>` to select a specific Neovim
binary. The pinned release is in `nvim/PIN` (`v0.10.4`). `--out <dir>` writes
recorded files elsewhere; `--force` re-records even when states already exist.

CI also records/checks this lane with the same pinned Neovim:
`.github/workflows/record-cassettes.yml`.

## Helix lane (GitHub Actions only)

Helix has no embeddable RPC. The `helix/` submodule is pinned to `25.07.1`
(`helix/PIN`); the workflow applies the test-only `helix/record.patch` to a
disposable checkout and runs a `record_cassettes` integration test from
Helix's own harness. **Do not build Helix locally.**

```sh
gh workflow run record-cassettes.yml -f mode=check -f target=helix
gh workflow run record-cassettes.yml -f mode=record -f target=helix
```

`record` uploads a `helix-cassettes` artifact. Download it, copy the JSON into
`src/vs/editor/contrib/helix/test/data/oracle/`, then run:

```sh
zig run scripts/oracle/generate_cassette_index.zig
zig build test-oracle
```

`check` compares a fresh recording with the committed files and fails on
drift. Pushes touching `scripts/oracle/**`, the cassette data, or the `helix`
submodule run `check` automatically.

The pinned Helix integration harness disables LSP (`lsp.enable = false`), so
the `helix_lsp_*` LSP-action cases record the key sequence's effect on editor
state (unchanged). The command each key dispatches is asserted by the native
engine tests, not by the cassette.

## Cassette format

One JSON file per case (see either `test/data/oracle/README.md`):
seed text/cursor, key tokens, and reference states. The Zig replay tests live
in the engines' `test/browser/*Cassette.test.zig` files; the shared parser is
`src/vs/editor/test/common/oracleCassette.zig`.

An unfinished `:` command sets the active buffer's `mode` to `command_line`.
Its `command_line.text` excludes the colon and `command_line.cursor` is a
one-based UTF-8 byte column in that text. The document cursor remains a
separate assertion. The Neovim recorder reads `getcmdline()` and `getcmdpos()`
inside a final expression mapping before `feedkeys` returns. The Helix patch
reads the command prompt on the compositor stack. Both editor and workbench
replay check the prompt, including its absence after Enter or Escape.
Helix replay also checks the primary selection's ordinal against the recorded
cursor list in document order.

Filenames must be lowercase ASCII (`a-z`, `0-9`, `_`, plus `.json`) so they
work on case-insensitive macOS and Windows filesystems. Distinguish uppercase
key cases with names such as `append_upper_a.json`, while keeping the original
case-sensitive `case` ID (`append_A`) and key tokens (`A`) unchanged.
The Neovim recorder accepts the original ID or the portable filename stem;
both recorders preserve the input filename in their output.

After adding or removing a cassette, regenerate the embedded indexes from
the checkout root. The generator and its tests require only Zig and Git.

```sh
zig run scripts/oracle/generate_cassette_index.zig
zig run scripts/oracle/generate_cassette_index.zig -- --check
zig test scripts/oracle/generate_cassette_index.zig
```

The read-only `--check` command validates both directories and the Git index,
so it rejects case aliases even if a case-insensitive checkout hides one of
them. CI runs this check before either reference recorder starts. Only the
Neovim recorder needs Python.

The corpus combines curated cases and generated coverage variants. See the
[Helix recording notes](../../src/vs/editor/contrib/helix/test/data/oracle/README.md)
for the verification status of local release captures. Use `<A-minus>` for
Alt and the hyphen key, as required by the Helix macro parser.
Every case has `seed.buffers` and `states[].buffers`; a
single-document case is simply a one-item array. `kind` is `editor` for the
single-editor oracle lanes and `workbench` for split/buffer cases that replay
through the terminal workbench. `zig build test-oracle-helix` and
`zig build test-oracle-vim` run the editor cases; `zig build test-oracle` runs
both. The replay asserts every recorded field: text, mode, selection count,
the raw anchor/head `selections` ranges, the cursor set and the viewport
`scroll.top_line`/`scroll.left` (plus `height`, the visible text rows). The
Helix cursor is the reference's `Range::cursor()` value (previous grapheme of a
forward head, otherwise the head), and seeds use the reference's one-grapheme
ranges. The Zig replay asserts both the raw `selections` and the **rendered
caret**: the editor's view cursor and the selection it paints must match the
reference cursor, so a caret placed on the selection head instead of the block
cell fails the cassette rather than only the raw range comparison.

The [Vim recorder](../../src/vs/editor/contrib/vim/test/data/oracle/README.md)
captures the inclusive Visual anchor and active cursor alongside the
directed ranges used by the editor. Blocks have one range per row.
The Neovim recorder sizes its window from `height`/`width` and captures
`winsaveview()` after a redraw; the Helix recorder sizes its inner viewport
from `height`. Both suites gate CI in the `Linux (tests)` job. Cases are
not removed or weakened to make either lane green.

Cases with `kind: "workbench"` seed named buffers plus
an active index, then record the active buffer/text/cursor, all buffer texts,
and a `layout` object. `layout.split` is `none`, `vertical`, `horizontal` or
`mixed`; `layout.groups` lists groups in spatial order, each with its tabs in
order and the active tab; `layout.active_group` is the active spatial group.
`vimWindowCassette.test.zig` and `helixWindowCassette.test.zig` replay those
cases through the terminal workbench with the real extension active, render
the group layout, and assert split orientation, spatial group order, tab order,
active tab and active group. `zig build test-window-cassettes` runs just that
lane (also part of the full `zig build test` suite); the editor-level oracle
lanes skip `kind: "workbench"`. The Vim recorder writes the seed files and
opens them; the Helix recorder switches the seeded view to the requested
active buffer before feeding keys.

## CI cost and limits

The Helix job is a manual/background GitHub Actions build of the pinned
submodule. It caches cargo and Helix `target/`; cold builds are the expensive
case. Standard runners are free for public repositories, subject to GitHub's
concurrency, 6-hour job, 10 GB cache, and artifact-storage limits. Artifacts
are kept for seven days. Cassettes are committed to the repository; the CI
cache is only a build accelerator, never the source of truth.
