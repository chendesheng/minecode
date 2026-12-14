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

## Post-migration verification

Recorded on the same macOS arm64 host and Zig 0.17.1 after the DOM-owner
migration. This is local evidence only: the live-terminal walkthrough and
cross-platform CI were not run in this pass.

`zig build` and `zig build check` passed. `zig build check-tests` and
`zig build check-workbench` passed; the boundary check reported no
production or test framebuffer access in `src/vs/` or `src/extensions/`.
The follow-up retention audit moved the view bodies and row lists to retained
DOM reconciliation (`RowHost`/`ScrollView` now reflow geometry in place), so
repaint and resize no longer dispose visible row templates. The test count
grew with the added identity, disposal and hit-testing regressions.
After the final sash/terminal retention pass, the full run completed 160/160
steps: its uncached workbench/TUI shard reported 4,999 passed and 103 skipped
tests (5,102 total); the earlier balanced full run had reported 10,471 passed
and 139 skipped (10,610 total). Focused runs passed:
`test-terminal` 1,035/1,037 (2 skipped), `test-view` 912/912, and
`test-extension-host` 42/44 (2 skipped). Layer reruns during integration
reported `ui-test` 586/587 (1 skipped), `test-base` 542/555 (13 skipped),
`test-editor-core` 500/507 (7 skipped), `test-editor` 2,230/2,240 (10 skipped),
`test-workbench` 2,695/2,703 (8 skipped), and `test-tui` 2,301/2,396
(95 skipped). The existing golden frame hashes were unchanged; the additional
coverage is in the list/tree template, drag snapshot, pane-ownership,
compressed test-result, diff-chrome reconciliation and resize-retention
regressions, plus the terminal run-node and sash-overlay retention cases.

`zig build bench-tree --summary all` again completed 5/5 tests (22/22 steps).
The model-only rows kept the same allocation and byte counts. Two post-change
samples give these ns/op ranges beside the pre-change value:

| Metric | Baseline ns/op | Post-change ns/op |
| --- | ---: | ---: |
| IndexTreeModel.splice(build 1120) | 402729.2 | 285323.6-644830.6 |
| IndexTreeModel.splice(replace mid 100/500) | 9682.9 | 9519.6-20230.6 |
| ObjectTreeModel.setChildren(build 1120) | 1662038.9 | 1399493.1-1546690.3 |
| DataTree.setInput(1120 nodes) | 781254.2 | 716295.8-761736.1 |
| AsyncDataTree.setInput+expand(20 folders) | 567772.2 | 527775.0-550786.1 |
| CompressibleAsyncDataTree.setInput+expand(270) | 2084979.1 | 1932733.4-2013912.5 |

The two rendering benchmarks changed work, so they are not a like-for-like
comparison: `ObjectTree.render(sticky scroll, 30 rows)` became
`ObjectTree.renderDom+paintFrame(sticky scroll, 30 rows)` (5,115.4 ns/op,
0 allocs, 0.3 bytes → 172,126.4-182,119.8 ns/op, 1 alloc, 144.7 bytes), and
`CompressibleObjectTree.render(sticky overflow)` became
`CompressibleObjectTree.renderDom+paintFrame(sticky overflow)` (2,383.9 ns/op,
0.01 allocs, 1.8 bytes → 68,224.8-72,446.1 ns/op, 1.01 allocs, 146.2 bytes).
The new path mounts and paints the owning window instead of calling a
cell-only row painter; single-sample model timing is noisy, while the retained
allocation/byte counts match the baseline.
