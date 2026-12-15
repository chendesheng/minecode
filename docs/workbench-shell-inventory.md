# Remaining TUI workbench shell inventory

Generated from the current working tree for the removal plan. Line counts are diagnostics; ownership and observable behavior are the completion criteria.

| File | Lines | Top-level functions | Methods | State fields |
| --- | ---: | ---: | ---: | ---: |
| `src/tui/app.zig` | 1134 | 6 | 8 | 22 |
| `src/tui/workbench.zig` | 1569 | 68 | 20 | 24 |
| `src/tui/workbenchWindow.zig` | 7196 | 77 | 378 | 272 |
| `src/tui/workbenchServices.zig` | 401 | 8 | 0 | 0 |

## Direct importers (production and tests)

### `app.zig`

- `src/main.zig`
- `src/tui/app.test.zig`
- `src/tui/benchmark.zig`
- `src/tui/workbench.test.zig`
- `src/tui_tests.zig`

### `workbench.zig`

- `src/extension_host_tests.zig`
- `src/tui/app.test.zig`
- `src/tui/app.zig`
- `src/tui/benchmark.zig`
- `src/tui/test/goldenFrame.zig`
- `src/tui/workbench.test.zig`
- `src/tui/workbenchWindow.zig`
- `src/tui_tests.zig`

### `workbenchWindow.zig`

- `src/tui/app.zig`
- `src/tui/gitTestFixture.zig`
- `src/tui/workbench.test.zig`
- `src/tui/workbench.zig`
- `src/tui/workbenchServices.zig`

### `workbenchServices.zig`

- `src/tui/workbenchWindow.zig`

## Current production dependency exceptions

`scripts/check-workbench.zig` lists these sources as reachable from `src/main.zig`:

- `src/tui/app.zig`
- `src/tui/workbench.zig`
- `src/tui/workbenchWindow.zig`
- `src/tui/workbenchServices.zig`

`scripts/workbench-imports.txt` currently has these TUI host adapter edges:

- `src/tui/workbenchWindow.zig -> src/vs/workbench/browser/workbench.zig`

