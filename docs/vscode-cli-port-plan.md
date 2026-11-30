# VS Code CLI port plan

Minecode will use the same argument parsing and command dispatch rules as the
pinned VS Code desktop CLI for editor launches and extension management. Port
the parser first so every command uses the same rules for aliases, operands,
repeated flags, and diagnostics.

## 1. Port minimist 1.2.8

The desktop CLI imports `minimist` in
[`argv.ts`](../vscode/src/vs/platform/environment/node/argv.ts).
The [upstream lockfile](../vscode/pnpm-lock.yaml) resolves it to 1.2.8.

- Port the locked release as a standalone Zig module. Its inputs are argument
  strings and parser options. Its output holds positional arguments and named
  values with explicit ownership. Keep filesystem, editor, and terminal
  dependencies out of the module.
- Port the library tests, including aliases, grouped short flags, inline
  values, boolean negation, repeated values, numeric coercion, and the
  `--` terminator. Register them in the Zig test build.
- Verify this stage independently by running the same argument vectors through
  the JavaScript release and the Zig port and comparing the parsed values.

## 2. Port VS Code's argument layer

- Mirror the option descriptions, `parseArgs`, diagnostics, and help formatting
  in the upstream environment modules. Preserve VS Code's handling of declared
  `no-` options, empty and repeated values, deprecated spellings, and unknown
  flags. Port the upstream [argument and help tests](../vscode/src/vs/platform/environment/test/node/argv.test.ts).
- Replace the handwritten loop in Minecode startup. Preserve `--preview`,
  `--session`, directory overrides, `--enable-proposed-api`, and the current
  behavior for launches with files, folders, or no operands.
- Use the option descriptions to generate help for implemented commands.
  Dispatch help, version, and extension management before opening a workspace
  or initializing the terminal.

## 3. Connect editor launch parameters

| Parameter | Required behavior |
| --- | --- |
| `-h`, `--help` | Print Minecode usage, supported options, aliases, and operands. Exit successfully with stdout redirected and no TTY. |
| `-v`, `--version` | Print Minecode build information in the upstream version format and exit. |
| `-g`, `--goto file:line[:character]` | Port upstream position parsing, including Windows drive letters. Carry the selection in the editor-open request and reveal it on first display. |
| `-d`, `--diff original modified` | Open a single diff editor through the workbench diff input. Preserve original and modified operand order. |
| `-m`, `--merge input1 input2 base result` | Port the missing merge input, model, pane, and registration. Open the three-way merge editor, allow conflict resolution, and save to the result path. |

Exercise the commands through the executable. Check help and version output
and exit status without a TTY. In the TUI, verify the initial caret, the
contents on each side of the diff, and the saved result of a conflicting
merge. Match the pinned CLI's handling of malformed operands.

## 4. Connect headless extension management

Follow upstream [dispatch](../vscode/src/vs/code/node/cliProcessMain.ts) and
[extension command behavior](../vscode/src/vs/platform/extensionManagement/common/extensionManagementCLI.ts).
Use Minecode's default profile, directory overrides, scanner, transactional
installer, and Open VSX gallery. When commands are combined, apply the
following precedence.

1. `--list-extensions` prints sorted, deduplicated user extension IDs. Support
   `--show-versions`, case-insensitive `--category <name>`, and listing valid
   categories when the value is empty.
2. `--install-extension` accepts repeated IDs or local VSIX paths. Support
   exact versions, `@prerelease`, `--pre-release`, and `--force`. Preserve
   upstream handling of already-installed versions.
3. `--uninstall-extension` accepts repeated IDs or VSIX paths. Resolve a VSIX
   identity from its manifest. Preserve upstream behavior for missing
   extensions, system extensions, and user-installed extensions marked built-in.
4. `--update-extensions` queries compatible versions for eligible installed
   extensions, honors their release channels, and reports individual outcomes.

Test the executable with redirected streams and temporary directories. Install
a fixture VSIX, list its ID and version, uninstall it, and verify the empty
inventory. Use deterministic gallery fixtures for version selection, updates,
force behavior, and partial failures. Check stdout, stderr, and exit status.

## File and folder changes

Paths below are relative to the repository root. **Add** identifies a proposed
file or directory. **Change** identifies an existing implementation or test.
**Reuse** identifies a dependency that already implements part of the behavior.

### 1. Standalone parser and build wiring

| Action | Path | Change |
| --- | --- | --- |
| Add | `minimist/build.zig`, `minimist/build.zig.zon`, `minimist/index.zig` | Create a standalone Zig package for minimist 1.2.8. Export the parser, its options, and the owned result from the package root. |
| Add | `minimist/test/` | Mirror the upstream test basenames in Zig. Add shared cases for running identical argv and option vectors against the JavaScript and Zig implementations. Keep the JavaScript reference runner in this test directory. |
| Change | `build.zig.zon`, `build.zig` | Declare the local package, import it into the CLI and its test modules, and run its Zig tests with the normal test target. Supply the built executable path to subprocess tests. |
| Change | `THIRD_PARTY_NOTICES.md` | Record the pinned minimist release and its license attribution. |

### 2. Argument parsing and process entry

| Action | Path | Change |
| --- | --- | --- |
| Add | `src/vs/platform/environment/common/argv.zig` | Define the typed native argument result, including positional operands, editor modes, and repeatable extension options. |
| Add | `src/vs/platform/environment/node/argv.zig` | Port the option table, minimist wrapper, normalization, and help and version formatters. Use the table for aliases and help text. |
| Add | `src/vs/platform/environment/node/argvHelper.zig` | Validate launch arguments, including goto syntax, and report warnings through a supplied writer. |
| Add | `src/vs/code/node/cli.zig`, `src/vs/code/node/cliProcessMain.zig` | The first selects help, version, extension management, or an interactive launch. The second composes services for headless extension commands and returns their exit status. |
| Change | `src/tui/app.zig` | Replace the handwritten parsing loop. Supply process I/O and Minecode's session and preview options, dispatch headless commands before terminal setup, and pass parsed editor requests into startup. |
| Change | `build.zig`, `src/vs/platform/product/common/product.zig` | Supply Minecode's build version and revision for version output. The existing product engine version identifies VS Code extension compatibility. |
| Add | `src/vs/platform/environment/test/node/argv.test.zig` | Port the pinned `formatOptions` and `parseArgs` suites, including reporter assertions. |

### 3. Editor startup, diff, and merge

| Action | Path | Change |
| --- | --- | --- |
| Reuse | `src/vs/base/common/extpath.zig` | Call the existing `parseLineAndColumnAware` after goto validation. Exercise drive-letter paths and selection placement through startup tests. |
| Change | `src/vs/workbench/browser/layout.zig`, `src/vs/workbench/common/editor.zig` | Carry initial file requests and selections. Mirror upstream layout's conversion of two diff resources or four merge resources into a single editor input. |
| Change | `src/vs/workbench/services/editor/common/editorService.zig`, `src/vs/workbench/services/editor/browser/editorService.zig` | Route resource selections, file-to-file comparisons, and merge inputs through the editor service and registered panes. |
| Reuse | `src/vs/workbench/common/editor/diffEditorInput.zig`, `src/vs/workbench/browser/parts/editor/textDiffEditor.zig` | Use the existing original/modified identity and diff pane. Both CLI operands are file resources and can belong to different directories. |
| Add | `src/vs/workbench/contrib/mergeEditor/common/mergeEditor.zig` and `browser/` in the same contribution | Mirror the upstream contribution. Add `browser/mergeEditorInput.zig`, `mergeEditorInputModel.zig`, `mergeEditorSerializer.zig`, and `mergeEditor.contribution.zig` for resource identity, model resolution, restoration, and registration. |
| Add | `src/vs/workbench/contrib/mergeEditor/browser/model/` | Port `mergeEditorModel`, `modifiedBaseRange`, `textModelDiffs`, `diffComputer`, `editing`, `lineRange`, `mapping`, and `rangeUtils` as sibling Zig files. These own conflict computation, accepted changes, and result edits. |
| Add | `src/vs/workbench/contrib/mergeEditor/browser/view/` and sibling `commands/` | Port the merge pane, view model, pane alignment, gutter and conflict actions, child editor views under `view/editors/`, and command handlers. Port the pane stylesheet as `view/media/mergeEditor_css.zig`. |
| Change | `src/vs/workbench/workbench.common.main.zig`, `src/vs/editor/browser/editorCss.zig` | Register the merge contribution and its stylesheet through the existing registries. |
| Add | `src/vs/workbench/contrib/mergeEditor/test/browser/mapping.test.zig`, `src/vs/workbench/contrib/mergeEditor/test/browser/model.test.zig` | Mirror the two pinned upstream merge suites and their assertions. |
| Change | `src/vs/workbench/test/browser/layout.test.zig`, `src/tui/workbench.test.zig` | Check operand routing, visible goto selection, diff side order, conflict resolution, and saving the result without modifying the three source files. |

### 4. Extension management, end-to-end checks, and documentation

| Action | Path | Change |
| --- | --- | --- |
| Add | `src/vs/platform/extensionManagement/common/extensionManagementCLI.zig` | Own list, install, uninstall, and update orchestration, including filtering, repeated operands, command messages, and per-item outcomes. |
| Reuse | `src/tui/vscodeProfile.zig`, `src/vs/platform/extensionManagement/common/extensionsScannerService.zig`, `extensionsProfileScannerService.zig` in the same folder | Resolve the same directories as interactive startup, then read the selected user inventory and its version metadata. Pass resolved locations to the portable command handler. |
| Reuse | `src/vs/platform/extensionManagement/common/extensionGalleryService.zig`, `src/vs/platform/extensionManagement/node/extensionManagementService.zig` | Use the Open VSX resolver and existing install and uninstall transactions. Add any missing shared operation at its service owner, including VSIX manifest identity lookup for uninstall. |
| Add | `src/vs/platform/extensionManagement/test/common/extensionManagementCLI.test.zig` | Exercise CLI outcomes with deterministic gallery responses. Reuse VSIX assets under `src/vs/platform/extensionManagement/test/node/`. |
| Add | `src/vs/code/test/node/cli.test.zig` | Add Minecode subprocess tests for stdout, stderr, exit status, temporary profiles, and headless dispatch with redirected streams. |
| Change | `src/tests.zig` | Register the new environment, extension CLI, merge, and executable test files. |
| Change | `README.md`, `docs/usage.md`, `docs/design.md` | Document the shipped commands, runnable examples, implementation owners, and remaining gaps. |
| Change | `docs/css.md`, `docs/terminal-ui.md` | Record the merge stylesheet's class range and terminal adaptations for merge panes, gutters, and conflict actions. |

## Completion checks

Update the usage guide and port ledger as each command becomes functional.
Verify ordinary file, folder, session, and preview launches alongside the new
commands. Run the repository build, tests, workbench boundary check, Zig
formatting check, and Git diff check for the implementation changes.
