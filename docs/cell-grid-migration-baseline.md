# Cell-grid migration baseline

Recorded for `docs/cell-grid-migration-plan.md` at `d569579ea` on 2026-12-14,
before changing production code. Host: macOS arm64 (Apple M1 Pro), Zig 0.17.1.

## Literal inventory

`git grep -lF -e 'CellGrid' -e 'ui.Frame' -- src` matched **81** tracked files:
62 under `src/vs/`, 2 under `src/extensions/`, and 2 under `src/tui/` for the
individual literal counts in the plan, with the overlap and test/helper files
accounting for the remaining literals. The indirect pattern
`\.(grid|frame|paintInto|paintElementInto|paintFrame)\(|[.]next[.]|skipCellRow`
matched 566 lines. These numbers count comments and tests and are not the
ownership boundary; they are the starting inventory to re-run per stage.

## Layer suites

All commands used the default Debug build and completed successfully before
production changes. `--summary all` reports:

| Command (combined invocation) | Passed | Skipped | Total |
| --- | ---: | ---: | ---: |
| `zig build ui-test test-base test-terminal` | 1617 | 3 | 1620 |
| `zig build test-editor test-platform test-tui` | 5329 | 108 | 5437 |

Per executable result lines:

| Step | Passed | Skipped | Total |
| --- | ---: | ---: | ---: |
| `ui-test` | 575 | 1 | 576 |
| `test-terminal` | 1035 | 2 | 1037 |
| `test-editor` | 2223 | 10 | 2233 |
| `test-platform` | 815 | 3 | 818 |
| `test-tui` | 2291 | 95 | 2386 |
| `test-base` | successful cached run (no count emitted) | — | — |

The runs also exercise the input regressions listed by stage 1: pointer capture
and synthetic keys in `ui/tests/event.zig`, hit testing in `ui/tests/box.zig`,
mounted body and sash capture in `viewPaneContainer.test.zig`, and tab focus
across redraw/key bubbling in `workbench.test.zig`.

## Representative frame coverage

The baseline frame assertions passed in `test-tui`. Existing golden fixtures
compare full row text from the owning workbench window:

| Fixture | SHA-256 |
| --- | --- |
| `chrome-empty-80x24.txt` | `e6124d270c6c47c494e6b286812269cede360627f4586f815c5101e4349d4fb1` |
| `chrome-workspace-80x24.txt` | `b4e5d5bc1e444e37f5966caf7bff94825e155ad09ee2de209252ea704ebbfc87` |
| `chrome-dialog-80x24.txt` | `2da634e26e7dfb231e2f012838384fd4e7b5ad19b8082b9d1b1c17376ac83fcb` |

Additional baseline assertions cover the requested frame conditions:

- resize and narrow layout: `Surface: resize replaces the frame and re-solves
  layout`, the breadcrumb viewport resize test, quick-pick resize/focus, and
  workbench layout tests such as `Workbench: centered layout narrows and
  centers the editor part`;
- wide glyphs/graphemes: `paint: wide glyph writes a continuation cell`,
  `paint: default measure paints a CJK glyph as a wide cell`, and
  `terminalView: paints styles, graphemes and wide glyphs across a row span`;
- styled blanks and borders: `Surface: cell borders paint edges and fall back to
  glyphs`, `Workbench: cell borders remove the split gutter`, and the
  with/without cell-border outline tests;
- overlays and the focused text cursor: `overlay surface paints popups above
  the UI surface and cell content`, the quick-pick caret/placeholder test, and
  the workbench dialog golden frame.

Frame buffers were reused behind these assertions, so consumers copied values
before repainting. Later stages must preserve those observations through the
owning `ui.Window`, not a writable test target.

## Tree benchmark

`zig build bench-tree --summary all` completed with 5/5 tests, 22/22 build
steps, default Debug mode, 30-500 operations per metric, and the benchmark's
counting allocator over `std.heap.page_allocator`. Fixtures include 1,120-node
index/object trees, 600-node compressed trees, 30 rendered rows, and the
DataTree/AsyncDataTree fixtures. Baseline samples (ns/op, allocs/op,
bytes/op):

| Metric | ns/op | allocs/op | bytes/op |
| --- | ---: | ---: | ---: |
| IndexTreeModel.splice(build 1120) | 402729.2 | 130.00 | 122904.0 |
| IndexTreeModel.splice(replace mid 100/500) | 9682.9 | 0.00 | 0.0 |
| ObjectTreeModel.setChildren(build 1120) | 1662038.9 | 139.00 | 176026.0 |
| ObjectTree.render(sticky scroll, 30 rows) | 5115.4 | 0.00 | 0.3 |
| CompressibleObjectTree.render(sticky overflow) | 2383.9 | 0.01 | 1.8 |
| DataTree.setInput(1120 nodes) | 781254.2 | 8.97 | 10204.2 |
| AsyncDataTree.setInput+expand(20 folders) | 567772.2 | 8.07 | 7458.7 |
| CompressibleAsyncDataTree.setInput+expand(270) | 2084979.1 | 38.60 | 22537.6 |

The remaining metric rows and raw logs were retained in the ignored
`.zig-tmp/cell-grid-baseline/` directory for local comparison; rendering
benchmark changes must be reported separately from model-only like-for-like
measurements.
