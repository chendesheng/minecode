# Remaining TUI workbench shell inventory

Updated after moving the four terminal shell adapters out of `src/tui/`.
Line counts are diagnostics; ownership and observable behavior are the
completion criteria. No production source imports `src/tui/`.

| File | Lines | Role |
| --- | ---: | --- |
| `src/vs/workbench/electron-browser/terminalWorkbench.zig` | 6776 | Concrete native TerminalWorkbench window, service storage, remaining feature state and callbacks |
| `src/vs/workbench/electron-browser/terminalHost.zig` | 1546 | Terminal readiness loop, frame preparation, caret resolution and input routing |
| `src/vs/workbench/electron-browser/terminalServices.zig` | 400 | Terminal/theme/extension runtime adapters over the concrete window |
| `src/vs/workbench/electron-browser/desktop.main.zig` | 1438 | Desktop window lifecycle plus the merged renderer bootstrap (`DesktopMain.open` work-in-progress): window startup, extension launch, session lifetime and input delivery |

## Direct importers (production and tests)

### `terminalWorkbench.zig`

- `src/vs/workbench/electron-browser/terminalHost.zig`
- `src/vs/workbench/electron-browser/terminalServices.zig`
- `src/vs/workbench/electron-browser/desktop.main.zig`
- `src/vs/workbench/electron-browser/desktopKeybindings.zig` (comment)
- `src/tui/workbench.test.zig`
- `src/tui/gitTestFixture.zig`

### `terminalHost.zig`

- `src/vs/workbench/electron-browser/terminalWorkbench.zig`
- `src/vs/workbench/electron-browser/desktop.main.zig`
- `src/tui/app.test.zig`
- `src/tui/benchmark.zig`
- `src/tui/test/goldenFrame.zig`
- `src/tui/workbench.test.zig`
- `src/tui_tests.zig`
- `src/extension_host_tests.zig`

### `terminalServices.zig`

- `src/vs/workbench/electron-browser/terminalWorkbench.zig`

### `desktop.main.zig`

- `src/vs/code/electron-main/app.zig`
- `src/main.zig` (launcher)
- `src/tui/app.test.zig`

## Current production dependency exceptions

`scripts/check-workbench.zig` lists no production `src/tui/` exceptions.

`scripts/workbench-imports.txt` has this composition edge:

- `src/vs/workbench/electron-browser/desktop.main.zig -> src/vs/workbench/browser/workbench.zig`

The containing directories still hold the feature-state and routing
responsibilities that the removal plan's remaining phases must split into
their VS Code owners. The local task service's terminal host now lives in
`src/vs/workbench/contrib/tasks/browser/taskTerminalHost.zig` (367 lines);
the focus-hints overlay lifecycle lives in
`src/vs/workbench/contrib/hints/browser/focusHintsController.zig` (152 lines);
list type-navigation/tree-find state lives in the platform list owner
`src/vs/platform/list/browser/listSearch.zig` (366 lines); the window theme
service lifecycle is in `src/vs/workbench/services/themes/browser/workbenchThemeController.zig`
(151 lines); the Problems view state is in
`src/vs/workbench/contrib/markers/browser/markersWindowController.zig` (123 lines).
