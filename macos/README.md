# Minecode.app

This local Apple Silicon prototype runs the Minecode workbench in a single
AppKit window. GhosttyKit owns the PTY, Metal renderer, font grid and Kitty
graphics. The app bundles the built-in extensions, extension host scripts,
Ghostty shell integration files and terminfo. Minecode supplies the surface
colors, so the bundle omits Ghostty's themes. Ghostty.app is unnecessary.

`Contents/MacOS/Minecode` runs in two processes. Only the window process
initializes GhosttyKit. After the native picker returns, it creates one
surface and runs the same executable with `--minecode-desktop` on its PTY.
This child enters the Zig editor directly and handles its own terminal modes
and signals. The window and integrated terminal share one compiled copy of
Ghostty's terminal engine. Each terminal has its own PTY and screen state.
Only the window creates a Metal renderer.
CLI arguments such as `--version` go directly to the editor. The standalone
`zig build` CLI remains separate.

The app includes no Bun or Node.js executable. The extension host uses a
locally installed Bun 1.5+ or falls back to Node.js. For Finder launches the
app appends `~/.bun/bin`, `/opt/homebrew/bin` and `/usr/local/bin` to the
inherited PATH. Extensions that need the JavaScript host require one of
these runtimes.

Desktop packaging minifies the built-in extension scripts and bundles KaTeX
and parse5 into the Markdown math renderer. It omits the browser fonts and
stylesheets, the ripgrep executable and the native spdlog package. Workspace
search runs in Zig and the extension host uses its RPC logger.
GitHub authentication is included. Microsoft account sign-in, including
Microsoft Entra sign-in for GitHub, requires a separate authentication
provider. These packaging choices apply only to Minecode.app.

## Build and launch

Use the project's Zig 0.17 toolchain, Bun 1.5+ to build the host scripts,
and Xcode with its Metal toolchain.
If `xcrun -sdk macosx metal --version` fails, run
`xcodebuild -downloadComponent MetalToolchain`. From the checkout root run

```sh
git submodule update --init --depth 1 vscode vscode-textmate
(cd host && bun install --frozen-lockfile)
./scripts/build-macos-app.sh
open dist/Minecode.app
```

Each build produces `dist/Minecode.app` and a compressed, read-only
`dist/Minecode.dmg`. To install, open the disk image and drag Minecode
onto the Applications shortcut.

The first build downloads and verifies Ghostty 1.4.0. The build entry points
in `macos/ghostty/` use that distribution's build modules to compile the
GhosttyKit API and Minecode's VT adapter together in one static library.
Both use the same terminal types and PNG decoder. The standalone CLI and
its tests continue to use the separate libghostty-vt pin in `build.zig.zon`.
The embedding API is version-specific. The default build uses
ReleaseFast with debug information. Pass `--debug` for a faster development
build. The bundle is ad-hoc signed for local use and targets the build Mac's
OS version. It has no Developer ID signature or notarization.

## Controls

The native picker opens one file or folder. Cancelling it exits the app.
The menu contains About Minecode, Settings (⌘,), a separator and Quit (⌘Q).
The About menu item uses the bundle name and has no icon.
The top-right title bar buttons toggle the primary side bar, toggle the
panel and open Settings. The shaded pane in each layout icon follows the
workbench's visibility state, including changes made with keyboard shortcuts.
Closing the window and Quit both use the workbench shutdown lifecycle, including
Hot Exit and save prompts. The child can cancel Quit.

The workbench draws beneath the native window controls. The drag area, margins
and default status bar follow `sideBar.background`. Each part keeps its own
background under its border, including `editor.background` for the editor.
Quick Access (Ctrl+P) opens over the title bar without moving the editor.
The popup stays centered and clears the native buttons. If fewer than 20
columns fit between the two margins, it opens below the buttons.

Dragging a window edge snaps the terminal area to whole columns and rows.
The frame also includes 2 points on each side, 6 above and 2 below.
If a cell dimension falls on a half point on a Retina display, that axis
steps by two cells so the window still fits whole points. Changing fonts
realigns a normal window while keeping its top-left corner in place.

The surface uses a private Ghostty configuration with cleared keybindings.
Minecode retains its terminal shortcuts. Option acts as Alt and ⌘V pastes text.
Right-click reaches the workbench context menu. OSC 22 mouse shapes map to
system cursors, with an arrow for unsupported shapes.

Use Minecode Settings or `settings.json` to change the font. For example,

```json
{
  "editor.fontFamily": "'JetBrains Mono', Menlo, monospace",
  "editor.fontSize": 14
}
```

These settings are registered only inside the app. Reset restores the macOS
VS Code defaults of Menlo, Monaco, Courier New, monospace and size 12.
The size range is 6–100 logical pixels. A single grid follows the active
editor's effective settings, including language overrides. The host translates
a comma-separated family list into Ghostty fallbacks. It does not parse CSS.

A private per-window Unix socket carries layout, Settings and Quit requests to the
existing workbench commands. AppKit also sends the title bar height and
window button clearance in cells when the font or display scale changes.
The workbench returns layout, font and color updates and shutdown vetoes.
The socket path is passed only to the bundled child. Ordinary CLI sessions
and nested terminals retain their own configuration.

## Verification

Run `zig build check check-workbench test-editor` for the Zig checks.
After building, run `macos/Tests/smoke.sh` in a graphical macOS session.
Pass `--debug` to both scripts when testing the debug build. The smoke test
checks the packaged executable and relinks the same static editor with a
test-only picker bypass. It runs with a disposable profile and a Finder-like
PATH and checks that the extension host starts using an installed runtime.
It exercises file and folder opening, About, menu shortcuts, live font
changes and reset, resizing, Quick Access placement in the title bar,
text composition, right-click, save cancellation,
retry, shell output in an integrated terminal and Kitty image placeholders.
It also checks that both Ghostty entry points come from one object file.
To inspect the rendered pixels, open
`macos/Minecode.png` via the production picker.
