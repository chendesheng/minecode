# ui

A small, standalone Zig 0.17 terminal UI library. It is the rendering layer used
by the `minecode` workbench. It has no dependency on the editor.

The public module starts at [src/ui.zig](src/ui.zig). [tests/](tests/) holds the unit and stress suites and their fixtures. Runnable scenes live in [examples/](examples/) and benchmarks in [bench/](bench/).

The image path builds LunaSVG, ImageMagick 7 and pinned JPEG/PNG/TIFF/WebP/zlib
sources from git submodules. Initialize them before building:

```sh
git submodule update --init --depth 1 ui/third_party/ImageMagick ui/third_party/zlib ui/third_party/libpng ui/third_party/libjpeg-turbo ui/third_party/libtiff ui/third_party/libwebp ui/third_party/lunasvg
```

Versions, generated configuration headers and the cross-target checks are
documented in [native/README.md](native/README.md).

## Used by minecode

The workbench builds its window, editor chrome, side bar, panel, status bar,
dialogs, menus and quick input as `ui` nodes. The editor view
(`src/tui/editorView.zig`) uses the library's retained tree for the visible line
window and chrome, while the ported VS Code view parts produce the structured
line/decoration data it paints. `src/tui/workbench.zig` composites the parts
into one frame and writes the ANSI diff.

- Upstream editor `.css` files are ported by hand to typed class sheets; see
  [the CSS porting rules](../docs/css.md).
- The cell-border probe lives in `src/tui/cellBorders.zig`; kitty images and
  Markdown preview placeholders are consumed through the library's
  `ui/src/terminal/image.zig`.
- `zig build test` from the repository root runs [tests/tests.zig](tests/tests.zig)
  with the editor suite. The `Linux (tests)` CI job runs the stress
  scenarios and publishes the benchmark report.

## Cross-worker messaging

`ui/src/runtime/message_channel.zig` is a standalone, Node.js
`worker_threads`-inspired layer over Zig 0.17's `std.Io.Queue`:

- `Shared(T)`, `SharedSlice(T)` and `SharedBytes` are atomically refcounted
  immutable handles. Sharing is one atomic increment with no allocation or
  copy; the last release destroys the value.
- `Transfer(T)`, `OwnedBuffer(T)` and `OwnedBytes` move mutable ownership
  across threads without copying. `move()`/`take()` detach the sender so
  `defer` cleanup cannot double-free.
- `MessageChannel`, `MessagePort` and `Worker` provide non-blocking
  `postMessage` (inline ring buffer plus strict-FIFO overflow),
  `postMessageBlocking` for bounded backpressure, cooperative
  `receive`/`receiveBatch`/`receiveTimeout` on `WorkerIo` fibers, and
  `setWake` for event-loop integration.

- A DOM-like retained tree (`Node` is an element or text) with authored
  `Style` declarations. No CSS parser, no HTML parser and no selector engine:
  unset fields cascade from the parent's `ComputedStyle` when CSS makes the
  property inherited, and classes are integer IDs into a document-owned
  array-backed stylesheet. See “Styles, classes and cascade” below.
- A built-in `<spinner>` activity indicator (`doc.createElement(.spinner)`):
  a void replaced 1×1 element with two single-cell glyph variants, `.braille`
  (default, ten frames) and `.circle` (four frames). Callers set
  `Node.setAnimate(bool)` and `Node.setSpinnerVariant(...)`; the document
  tracks connected spinners and `Window` owns the hidden 100 ms animation
  wake (`Window.setAnimationScheduler` / `Window.tickAnimations`). Hosts that
  render animated scenes must install the scheduler; the workbench and the
  example runner/gallery do.
- A **derived layout box tree** separate from the DOM: a viewport root,
  principal boxes, anonymous inline/flex boxes and text boxes. Layout and paint
  operate on that tree. `Node.boundingRect()` reads the last solved box through
  the attached provider; `Window.ensureLayout()` refreshes geometry before a
  current measurement. DOM nodes do not store layout rects.
- Mutation-driven invalidation. The DOM reports tree/style/text changes to the
  attached box tree; boxes carry `needs_layout`, and the tree carries
  `needs_rebuild` / `needs_layout`. Mutations on a `Window` document also
  request a coalesced presentation from its scheduler. There is no
  document-level revision or dirty flag.
- Native `table` elements share columns across `thead`, `tbody` and `tfoot`.
  Rows grow with wrapped cells. The solver supports automatic layout with
  one cell per column and a shared terminal grid. Virtual rows can reuse
  the widths from `ui.table.project`. Headings, paragraphs, quotes,
  definition lists, rules, code, keycaps and inline formatting have typed
  DOM tags. Clicking a `summary` toggles its enclosing `details`.
- A fixed-point CSS layout pass with the box model: content `width`/`height`,
  margin, padding and border widths, box-drawing borders with an optional
  cell-border protocol path (the host probes the terminal; unsupported
  terminals keep the glyph fallback and its reserved cells), kitty image
  placeholders (see below), and
  absolute `left`/`top` anchoring the margin box. Block flow, inline text flow
  and flex formatting contexts share the derived tree. Backgrounds paint the
  border box and `overflow: hidden` clips to the padding box. The solver, text
  segments, box geometry and hit testing use signed Q25.6 `LayoutUnit` (one
  cell = 64 units). Only paint snaps edges to the whole-cell grid.
  Authored CSS lengths/percentages are `f32`; computed lengths resolve into
  fixed-point units. `ui.Rect` (`ui.style.Rect`) is the single rectangle
  type throughout UI, editor and workbench. Use `Rect.fromFloats(x, y, w, h)`
  for floating inputs and `floatX()/floatY()/floatW()/floatH()` when a scalar
  floating-point API needs a coordinate.
- CSS-style text flow: UAX #14 line breaking (Unicode 17 data), the
  `white-space` family, `word-break`/`overflow-wrap`, per-line `text-align`,
  `text-overflow: clip | ellipsis`, hanging spaces, tabs, and display-cell-aware
  wide text and grapheme clusters. Text boxes carry painted line fragments;
  non-atomic inline elements
  fragment across lines and paint their background and border per fragment.
  See “Text wrapping” below.
- Flex containers support `flex_direction`, `flex_wrap`, `justify_content`,
  `align_items`/`align_self`/`align_content`, `flex_grow`, `flex_shrink`,
  `flex_basis`, `order`, `gap`, auto margins and content-derived auto sizes.
  Bare text in a flex container becomes an anonymous flex item. `order` sorts
  the derived box children, so layout, paint order and hit testing agree.
  `min_width`/`max_width` clamp content-box widths; there is no
  `min-height`/`max-height` or grid layout. Inline line boxes follow CSS
  text flow and wrap at UAX #14 opportunities. See the limitations below.
- A reusable two-axis `ScrollView` for content that can overflow: a clipped
  viewport, whole-cell translated content, optional vertical and horizontal
  proportional scrollbars with themed track/thumb/hover/active colors, track
  click paging/centering, pointer-captured thumb dragging, visibility modes
  and wheel handling. One-row terminal horizontal bars use lower half blocks
  (`▄`) for the thumb and any colored track. The whole row accepts pointer
  input. Retained lists and panes reconfigure it in place instead
  of using native browser scrollbars. Set `scrollbar` or `horizontal_scrollbar` to
  `false` to scroll without reserving space for the corresponding bar. There
  is no CSS `overflow: scroll`; editor area vertical scrolling keeps its own
  view-model state.
- A reusable modal `Dialog` for confirmations: a warning icon, wrapped message
  and detail, up to three focusable buttons, keyboard wrapping and mouse
  press/release activation. It composites into a host `CellGrid` and dims the
  cells behind it. Browsers use a native dialog surface, so this is not a DOM
  widget.
- A host-composited native `ContextMenu`: the VS Code native context-menu item
  model (`label`, `type`, `accelerator`, `enabled`, `visible`, `checked`,
  `click`, `submenu`), rounded bordered popup levels, check/radio marks,
  separators, accelerators, submenus, keyboard navigation and mouse
  press/release handling. It is not a DOM node: the host renders it over its
  frame and routes input to it while open.
- A `Select` drop-down built from DOM `select`/`option` elements. The DOM owns
  the HTML selection model: `selectOptionAt`/`selectOptionCount`,
  `selectedIndex`, `selectValue`/`setSelectValue`, `option.value` falling back
  to the option text, disabled options, the first-enabled auto-selection and
  the reset that runs when options are inserted or the selected option is
  removed. `Element.selected` is the option's selectedness; `multiple` and
  `size` stay represented on the element. The widget paints the closed field
  (selected label plus marker) and opens an absolutely positioned list at the
  document root, so it overlays later content without a CSS stacking pass. A
  user change dispatches bubbling `input` then `change` `UiEvent`s on the
  select element; programmatic setters fire nothing. Keyboard (Up/Down,
  Home/End, Enter/Space, Escape, Tab commit, first-letter typeahead), pointer
  selection and disabled-option skipping follow the native control. The
  bordered control is three rows tall (label row plus frame); set `borderless`
  for a one-row, frame-less control such as a toolbar field, where
  `focus_background` replaces the focus border. It is a single-select
  drop-down: `<optgroup>`, multiple selection and the `size > 1` list box are
  not rendered.
- `RowHost`, the retained virtualized DOM row host used by the shared list/tree
  contract: pooled visible rows, template disposal and a sticky-row overlay.
- A double-buffered `CellGrid` renderer that emits only the ANSI frame diff.
  Cells can carry an independent underline color, emitted with SGR 58/59 so
  diagnostic squiggle colors do not have to replace the glyph foreground.
- Kitty graphics support in `ui/src/terminal/image.zig`: capability probe,
  PNG/RGBA transmission, animation frames (`a=f`) and playback control
  (`a=a`), virtual placements, image deletion and Unicode-placeholder cells
  (`U+10EEEE` + row/column diacritics + the image id in the foreground color).
  `Runtime` owns the id space. `Window.render` flushes queued uploads and
  placements after painting and before sending the frame. Hosts composing
  their own frames flush the runtime before `Window.present`.
  `putPlaceholder` writes ordinary cells so the
  frame diff, clipping and scrolling need no special image layer.
- An image pipeline for the DOM: `Node.setSrc(uri, io)` resolves the source
  against the document's base path, reads or fetches it (file, `data:` and
  `http(s)`) and caches the result per document. The shared decoder in
  `ui/src/image/decode.zig` passes PNG through unchanged. MagickWand handles
  JPEG, WebP, BMP and the first image in ICO, animated WebP and TIFF files.
  WebP lossless, lossy and alpha decoding comes from the pinned libwebp
  dependency. For animated GIFs the asynchronous DOM path publishes the first
  frame immediately. For visible
  images MagickWand composites one scene at a time, honoring frame offsets,
  transparency and disposal. Libpng encodes changed rectangles. The window
  schedules updates using the GIF delays and loop count, and edits a single
  kitty canvas in place. The loader retains the compressed source and root
  for replay. Each stream has a bounded set of canvases and one pending
  update. Synchronous loads and terminals without frame editing show the
  first frame. The
  media-preview decoder keeps the first GIF frame. LunaSVG
  renders static SVG to PNG using installed system fonts. External image
  references are disabled. Loads run as `ui.WorkerIo` fibers. Blocking I/O
  suspends
  to the worker and the completion resumes on the window thread,
  so the cache, terminal upload and layout are touched safely; a plain
  `std.Io` loads inline. On Windows the loader converts a decoded file URL
  such as `file:///D:/icons/logo.png` to `D:\icons\logo.png` before lookup.
  The painter uploads lazily and declares the kitty
  placement for the box's rendered grid. Remote fetching can be overridden by
  the host (`Store.remote_fetch`) to keep proxy, deadline and trust policy in
  the platform's request service; the host returns status, headers and body so
  the runtime's HTTP response cache (`ui/src/net/http_cache.zig`) can store the
  response, serve it fresh with `Age`, revalidate it with
  `If-None-Match`/`If-Modified-Since` and merge a `304`. The cache policy is
  ported from WebKit's `CacheValidation`/`NetworkCache` decisions; storage is a
  private in-memory LRU shared by every document on the runtime (no disk tier,
  redirect-chain status, range storage or async stale-while-revalidate).
  `Node.setImage` remains the explicit host-provided-payload path.
- A DOM `img` replaced element. `Node.setImage` publishes an image id and an
  intrinsic size in cells; layout treats the element as one atomic inline item
  (or a block, per its `display`) and sizes `width`/`height: auto` from the
  intrinsic size, scaling the other axis by the intrinsic ratio when one axis is
  definite. The painter writes the kitty placeholder cells, clipped like text
  but with image row/column indices that stay aligned when the image is partly
  scrolled out. With no usable image (missing, failed, still loading, or a
  runtime without placeholder support) the element paints its `alt` text in
  place, like a browser's broken-image fallback. Placements are capped to the
  kitty diacritic table (`ui.image.max_grid_index + 1` cells). See the Markdown
  preview and `example-image` for consumers.
- Keyboard and mouse events and focus: per-node listeners with
  capture/target/bubble, `Document.activeElement`, `focus`/`blur` plus
  `focusin`/`focusout`, and `Tab` traversal driven by `Element.focusable` /
  `Element.tab_index`. `Window.elementFromPoint` hit-tests the box tree against
  a viewport cell, and mouse presses focus the nearest focusable ancestor.
  Form controls also dispatch bubbling `input`/`change` `UiEvent`s through the
  same listener list. Terminal bytes are decoded by `ui.input.decode`.
- Mouse pointer shapes: `Style.pointer` is an inherited CSS-`cursor`-like
  property, `Window.pointerAt` resolves the computed shape from the box under
  a cell, and `ui.pointer` writes the kitty/xterm OSC 22 sequence when the
  top-level renderer's shape changes. See “Pointer shapes” below.
- No hidden globals; allocators are passed explicitly.

## Examples

```sh
zig build ui-example-hello    # colors, bold, backgrounds, inline text runs
zig build ui-example-list     # rows, alternating backgrounds, right-aligned columns
zig build ui-example-icons    # interactive: ui.Icon glyph list, two-cell boxes and text advance
zig build ui-example-spinner   # built-in <spinner>: braille and circle variants, animate property
zig build ui-example-layout   # absolute + percent layout, left/center/right text
zig build ui-example-flex     # flex row/column, wrap, grow, gaps, auto margins
zig build ui-example-flex-toolbar # grow spacer, justify-content, auto margins, order
zig build ui-example-flex-cards   # wrapping cards with gap and align-content
zig build ui-example-flex-columns # nested column/row flex, growing panels, footer
zig build ui-example-flex-reverse # row-reverse, column-reverse, wrap-reverse
zig build ui-example-width-bounds # block min/max width, wrapping and auto margins
zig build ui-example-flex-bounds  # flex grow/shrink/basis and column-stretch bounds
zig build ui-example-overflow # visible vs hidden/clip for text and absolute children
zig build ui-example-cjk     # CJK/emoji wrapping, clipping and ui.text ellipsis
zig build ui-example-wrap    # normal/nowrap/pre text flow, clipping vs ellipsis, alignment
zig build ui-example-borders  # margin, padding and border boxes, nested absolute child
zig build ui-example-table    # bordered table with aligned columns
zig build ui-example-markdown # Quick Open and a collapsible Full-Markdown.md
zig build ui-example-image    # terminal image: a block img downloaded from the web, an inline img and alt fallback
zig build ui-example-image -Durl=https://example.com/pic.png # pick the downloaded image
zig build ui-example-tree     # box-drawing file tree
zig build ui-example-styling  # text attributes, truecolor, background swatches
zig build ui-example-css      # class records, ordered merging and inheritance
zig build ui-example-focus    # interactive: Tab/Shift-Tab, Enter, activeElement
zig build ui-example-mouse    # interactive: hover/click/drag a list, wheel scrolling
zig build ui-example-mouse-events # interactive: hover/down/move/up/click/wheel log
zig build ui-example-todo     # interactive: TodoMVC input, wrapped list, filters and buttons
zig build ui-example-context-menu # interactive: native context menu, checks, submenu, keyboard
zig build ui-example-select    # interactive: select/option drop-downs, borderless row, disabled options, change events
zig build ui-example-inputbox # interactive: dense and framed input fields, focus border, Enter/Esc events
zig build ui-examples         # fullscreen gallery with a side navigation menu
```

Every example fills the terminal (80x24 when stdout is not a TTY), draws on the
alternate screen and reads input from stdin, so a pipe can drive an example
too; EOF exits. Examples that use the shared presenter wait for `q` (or
Ctrl-Q) to exit; `example-todo` owns its loop and `example-inputbox` declares
`quit_on_q = false`, so `q` is text there and Ctrl-Q exits.
The examples install a `SIGWINCH` handler backed by a self-pipe: hiding a
software keyboard or rotating the device wakes the loop, re-queries the
terminal size, calls `Window.resize` and rebuilds the scene at the new
viewport. The focus example handles Tab/Shift-Tab and Enter. The two mouse examples request SGR mouse reports (mode
1003/1006), so they accept real terminal input or piped `CSI < b ; x ; y M/m`
sequences; `example-mouse` shows selection, hover and wheel scrolling, and its
rows request the hand pointer through the OSC 22 path, while
`example-mouse-events` logs every mouse event with its hit-tested target and
uses `Node.setHoverStyle` to highlight the hovered zone. Hover over the one-cell
divider between **left** and **middle** to turn it cyan and request a resize
pointer. Move away to restore its gray background. `example-todo` is a
standalone TodoMVC scene with its own input loop: add todos through
`ui.InputBox`, toggle rows, edit a
focused row, filter All/Active/Completed, clear completed and toggle all.
The subtitle and long todo text wrap, and the list window scrolls in row cells.
`example-context-menu` demonstrates a native popup: click the `...` button or
press `m`, navigate with the arrows, open `View & Sort` with Right/Enter, and
dismiss with Escape or a click outside.
`example-icons` lists Nerd Font/Codicon glyphs as `ui.Icon` controls. Each row
shows the library-computed two-cell icon box next to the codepoint, the
one-cell terminal advance from `ui.text.width` and the reserved two-cell
`ui.text.iconWidth`; the caller supplies only the background/color. Up/Down
select, Enter/Space stars a row, clicking an icon counts a click, and `q`
quits.
`example-spinner` shows the built-in `<spinner>` element: both glyph variants
animate automatically, one row places spinners inline with text runs, and an
inactive row demonstrates `animate=false` (frame 0, no timer). The scene only
sets properties; the example host repaints animation wakes without rebuilding
the scene.
`example-markdown` supports dragging to select text across styles, images,
and wrapped lines. Double-click a word or triple-click a paragraph. Ctrl+C
and Ctrl+Insert copy the selected text in terminals that allow OSC 52 clipboard
writes. Hover over a code block and click the top-right icon to copy the
whole block, including lines outside the viewport. A successful write turns
the icon into a green check until the pointer leaves the code block.
Task rows use disabled `ui.Checkbox` controls with selectable labels.
The same gestures work in the gallery.

Use `ui.CopyButton.create(parent, options, action)` on a positioned container.
The button uses two cells and defaults to the Nerd Font copy and check icons.
Its action handles clicks, Enter and Space. Call `button.didCopy()` after
writing to the clipboard. Virtual views can supply a shared `ui.CopyButton.State`
and a stable item index to keep the check across remounts.

The Markdown example embeds [Full-Markdown.md by allysonsilva](https://gist.githubusercontent.com/allysonsilva/85fff14a22bbdf55485be947566cc09e/raw/fa8048a906ebed3c445d08b20c9173afd1b4a1e5/Full-Markdown.md)
and parses the local copy with GFM enabled. Click the triangle or filename
to collapse or expand it. Drag to select text and press Ctrl+C to copy.
The sample runs offline, uses alt text for remote images and displays
unsupported HTML as text. Only the example and gallery need the parser.

To make a disclosure, put a `.summary` and the body inside a `.details`
element. The first summary toggles the `open` attribute. A `.toggle` listener
on the parent can react to the new state, for example to resize a scroll view.

For a list, append `.li` children to a `.ul` or `.ol` node. The library
reserves space for the widest marker and aligns wrapped text automatically.
Nest another list inside an item to add a level. The Markdown example uses
`.display = .block` on task items so the checkbox occupies the bullet's place.

```zig
const list = try doc.createElement(.ol);
try list.setAttribute("start", "9");
_ = try parent.appendChild(list);
for ([_][]const u8{ "Install", "Launch" }) |label| {
    const item = try doc.createElement(.li);
    _ = try item.appendText(label);
    _ = try list.appendChild(item);
}
```

`example-image` demonstrates the DOM `img` element. The block image is the
Swift walkthrough animated GIF loaded directly as `<img src="<url>">` through
the ui image store (`Node.setSrc` with the runner's `ui.WorkerIo`); the caption
reports the decoded size and frame count, and a failed download keeps the alt
text. Terminals that support kitty animation play every frame; terminals
without animation keep the first frame. An atomic inline image shows the
explicit `Node.setImage` path, and a third `img` with no data paints its `alt`
text. The default URL is
`https://github.com/swiftlang/vscode-swift/raw/HEAD/assets/walkthrough/images/createNewProject.gif`;
`-Durl=https://…` selects another. It probes the terminal for kitty graphics and
Unicode placeholders after entering raw mode; kitty, Ghostty and Rex render the
pixels, and any other terminal shows the alt-text fallback. The scene is also
in the gallery.

`zig build ui-examples` opens the fullscreen gallery instead of running all
examples in sequence: a side navigation menu on the left and the selected
example in the content area. Up/Down, PageUp/PageDown, Home/End and the wheel
move the selection; hover/click selects a menu item; `q`/Ctrl-Q quits. Scenes
that own keyboard focus (TodoMVC, inputbox) receive keys in the gallery too;
while one is selected, Alt+Up/Down switches scenes and Ctrl-Q quits. Mouse events over the
content go to the example, so the mouse demos remain interactive there; run an
individual `example-*` step for a scene without the gallery chrome.

## Activity indicator

`<spinner>` is a built-in replaced element, not a custom element or CSS
animation. It draws one cell from its selected glyph table and a shared `Window`
timer advances connected animated spinners without dirtying layout.

```zig
const spinner = try doc.createElement(.spinner);
try spinner.setSpinnerVariant(.circle); // .braille is the default
try spinner.setAnimate(true);            // false paints frame 0
_ = try label.appendChild(spinner);
```

The document tracks active spinners and the window arms one host wake through
`Window.setAnimationScheduler`. A host implements the `schedule(?u64)` callback
to call `Window.tickAnimations()` at the deadline (the terminal host uses a
window-queue task; examples use their `WorkerIo` timer). Tests without a host
can call `Window.tickAnimations()` directly or install a fake scheduler.
Changing variants resets to frame 0; detaching pauses a spinner and
reattaching resumes it; `Document.clear` and node destruction unregister it.
The circle variant is used by workbench `~spin` labels; the braille variant is
the generic default. See [the spinner example](examples/spinner.zig) for a
runnable scene.

## Styles, classes and cascade

`Style` is a declaration: every field is optional, and `null` means “not
specified”. A box carries the resolved `ComputedStyle`; inherited properties
(`color`, text attributes, `white_space`, `word_break`, `overflow_wrap`,
`text_align`, `visibility`, `pointer`) come from the parent, everything else
from its initial value.

Class names are integers. Their declarations live in the document's dense
`ui.css.StyleTable`, so adding a class never passes a style record:

```zig
const Class = enum(u16) { panel, selected };

const styles = [_]ui.Style{
    .{ .padding = ui.EdgeDecl.all(1), .color = fg, .bold = true },
    .{ .background = selection, .bold = false },
};
try doc.registerSheet(.{ .base = 0, .styles = &styles });

const panel = try doc.createElement(.div);
try panel.setClasses(&.{ Class.panel, Class.selected });
_ = try panel.appendChild(try doc.createText("selected panel"));

// Later classes win; the inline declaration wins over all classes.
try panel.setStyle(.{ .position = .absolute, .width = .{ .cells = 24 } });

// The library helper returns the merged declaration, not a computed style.
const merged = doc.mergedClassStyle(&.{ Class.panel, Class.selected });
```

Class IDs index the array directly (O(1)); there is no hash map. `Sheet.base`
is optional: without it the sheet appends and `registerSheet` returns the first
ID; with it the module can declare a comptime enum range. Re-registering a base
range updates it in place. `Document.clear()` keeps the stylesheet.
`display: contents` threads its computed style to descendants and carries its
paint declarations in a paint delta; it has no box or hover target.

## Minimal use

```zig
const std = @import("std");
const ui = @import("ui");

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var surface = try ui.Window.init(allocator, .{ .cols = 40, .rows = 8 });
    defer surface.deinit();

    const doc = surface.document();
    const root = try doc.createElement(.div);
    try root.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    doc.setRoot(root);

    const label = try doc.createElement(.div);
    try label.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 2 },
        .top = .{ .cells = 1 },
        .width = .{ .cells = 20 },
        .height = .{ .cells = 1 },
    });
    _ = try label.appendChild(try doc.createText("hello"));
    _ = try root.appendChild(label);

    const io = init.io;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    try surface.render(&stdout.interface, .{});
    try stdout.interface.flush();
}
```

### Cell borders

`Window` can paint borders as terminal cell attributes instead of box-drawing
glyphs, using the draft `DCS 1 + b cell-border` protocol. The terminal must be
probed by the host: `src/tui/cellBorders.zig` sends the query followed by DA1.
Set `Options.cell_borders` or call `surface.setCellBorders(true)` once support
is known. In that mode border widths leave the box model (they no longer
reserve cells), and `paint.zig` puts centred strokes on the box's outer-edge
cells. Two adjacent boxes merge their shared edge in the terminal.

Without support, or with the option off, nothing changes: borders reserve cells
and `paint.zig` writes single-line box-drawing glyphs. The wire encoder emits
solid centred strokes below text; rounded joints, double/dashed/dotted lines and
the outside fill are stored in the model but not painted yet. A terminal that
does not understand the DCS ignores it, so the probe result is the only switch.

`Window.resize(cols, rows)` reallocates the double buffer, updates the
document viewport and invalidates the box tree; the next layout pass resolves
percentages and absolute geometry against the new size, and the next `render`
clears the terminal. With synchronized output enabled, the clear, image
placements and replacement grid share one update so the terminal can keep
the previous frame visible until the redraw completes.
Rebuild the tree (or update the parts whose build captured
the old size) after resizing. The library itself has no resize event: the host
handles `SIGWINCH` and calls `resize`, as `ui/examples/common.zig` does.

Text nodes are inline content. Position and size belong to the parent element;
use a box with a text child (as the examples do) rather than setting
`position`/`left`/`top` on a text node.

Direct writes to the public `Element.style`/`Text.style`/`Element.classes`
fields bypass mutation tracking. Use `Node.setStyle` / `Node.setClasses` (or
`addClass`/`removeClass`) so the attached layout observer sees the change.

## Keyboard and focus

```zig
const save = try doc.createElement(.div);
save.asElement().focusable = true;
save.asElement().tab_index = 0; // positive/0: Tab stop; negative: programmatic only
_ = try save.appendChild(try doc.createText("Save"));

try save.addEventListener(.{
    .context = self,
    .key_down = onKey,
    .focus = onFocus,
    .blur = onBlur,
});

// Keys go to Document.activeElement(), or the root when nothing is focused.
var events = try ui.input.decodeKeys(allocator, bytes);
defer events.deinit(allocator);
for (events.items) |event| {
    _ = doc.dispatchKey(event.key, event.mods);
}
```

Listeners can also use `capture = true`, `focus_in`/`focus_out` (bubbling), and
`stopPropagation` / `stopImmediatePropagation` / `preventDefault` on a
`ui.KeyEvent`. `doc.focus(node)` moves focus; `doc.blur()` clears it; `Tab` and
`Shift+Tab` are the default action of a non-prevented key event. Focus events
carry `related_target`; `focus_in`/`focus_out` run capture, target and bubble
passes and can be stopped with `stopPropagation`, but focus events are not
cancelable. A blur starts by clearing focus, so `activeElement()` is the root
during `blur`/`focusout`, and a handler that focuses another node aborts the
pending move (the requested node never receives `focus`/`focusin`).

`Tab` follows HTML: positive tabindex values first, then tabindex 0 in tree
order. A focused element with negative tabindex (or any non-tab-stop) is not in
the sequential order, so Tab continues from the nearest tab stop after/before it
in tree order. A mouse press records the sequential focus starting point, so
Tab after clicking non-focusable content continues from the click position
rather than restarting at the first stop. `activeElement()` returns the root as
the body fallback; `focusedElement()` returns the focused element or null.

A listener may add or remove listeners while an event is dispatching. Removed
listeners are skipped from that point on; each node snapshots its listener list
when the dispatch reaches it, so listeners appended to that node afterwards are
not visited by the current dispatch. A terminal only reports key presses, so
there is no `keyup`/`keypress` and no repeat flag.

Text runs in decoded events borrow the input buffer; dispatch them before
reusing that buffer.

## Mouse, hit testing and scrolling

`ui.input.decode` returns a mixed stream of keyboard and mouse items, in
arrival order. SGR reports (mode 1006) become `ui.MouseEvent`s with zero-based
cell coordinates; `decodeKeys` filters the stream for keyboard-only hosts.

```zig
var items = try ui.input.decode(allocator, bytes);
defer items.deinit(allocator);
for (items.items) |item| switch (item) {
    .key => |key_event| _ = doc.dispatchKey(key_event.key, key_event.mods),
    .mouse => |mouse| {
        const target = (try surface.elementFromPoint(mouse.x, mouse.y)) orelse doc.root.?;
        var event = mouse;
        doc.dispatchMouse(target, &event);
    },
    .focus => {},
};
```

`ui.DragSession(Source, Target, Payload)` uses these mouse events to run a local
drag. The host arms a draggable source on press and supplies `dragTarget` and
`dispatchDrag`. A `dragstart` handler can set a payload and transfer a painted
cell grid through `setDragImage`. A `dragover` handler accepts a target with
`preventDefault` and a move or copy effect. The session checks that target
again on release. Call `cancel` when the source is removed or the terminal
loses focus. Call `paintImage` after ordinary painting to draw the preview
without changing hit testing.

`Window.elementFromPoint` solves pending layout, walks the box tree in reverse
paint order and clips to `overflow: hidden`/`clip`, so the deepest, topmost
element under a cell wins. A text box reports its parent element, matching
`document.elementFromPoint`.

`Node.clippedBoundingRect()` applies ancestor overflow clips to the last
layout's border box. Keyboard hints use the intersection with the viewport
for placement and activation. They skip hidden elements and descendants of
hidden elements. A container that delegates clicks can set
`data-hint-ignore-self` to omit its own hint while keeping its children eligible.

Hint labels use lowercase letters. When more than 676 targets share a
level, labels grow to three or more letters to keep every placed target
reachable. A label still needs enough adjacent free cells on its row.

Listeners can handle `mouse_down`, `mouse_move`, `mouse_up`, `click` and
`wheel`; all run capture → target → bubble and honor `stopPropagation` /
`preventDefault`. A non-canceled press focuses the nearest focusable ancestor,
or blurs. Motion never changes focus; it only updates the hover target (see
below). Wheel deltas are in lines (±3 per notch, as in TermDOM) and cancelable;
the host decides what to scroll.

### Hover

An element declares a paint-only hover style; the library tracks the pointer
target from motion and paints the declaration on the target and its ancestors:

```zig
const action = try doc.createElement(.div);
try action.setHoverStyle(.{ .background = highlight, .color = white, .bold = true });

// In the host's mouse loop: dispatch the motion...
var move = mouse;
doc.dispatchMouse(target, &move);
// ...or, when the host hit-tests itself, report the pointer cell:
_ = try surface.updateHoverAt(mouse.x, mouse.y);
```

`Node.isHovered()` reports the inclusive ancestor chain (CSS `:hover`), while
`Document.hoverTarget()`/`setHoverTarget()`/`clearHover()` expose the underlying
state. `Window` remembers the last `updateHoverAt` cell, so a document rebuilt
under a stationary pointer keeps its highlight. `HoverStyle` has no layout
properties: hover never dirties or re-runs layout. `HoverStyle.visibility`
overlays paint visibility on the hovered element and its descendants, so a
hovered container can reveal a child that is `visibility: hidden` (the terminal
substitute for a `:hover` descendant rule; there is still no selector engine). There are no `mouseenter`/
`mouseleave` events or transitions; a retained surface repaints when
`updateHoverAt` reports a change (the one-row header simply repaints each frame).

There is no library click synthesis or drag state: those belong to the host.
The editor view does the press/drag/click synthesis and wheel scrolling. Widgets
that need hover behavior beyond painting still observe `mouse_move` with
`button == .none`, reported under terminal mode 1003.

`ui.input.decode` decodes both idle and button-held motion because mode 1003 is
requested. It does not decode legacy X10 mouse reports, double-click counts, or
terminal focus reports.

`InputBox` turns a left click or held-button motion into a byte caret, mapping
the cell through the visible window (wide characters choose the nearest
boundary). Clicking a find toggle or its `All` button runs that control; the
widget tracks the hovered control and clears it when idle motion leaves the bar.

## Pointer shapes

`Style.pointer` requests a mouse pointer shape, like CSS `cursor`. It is
inherited: `null` keeps the parent's computed value, and an explicit `.default`
overrides an inherited shape. The initial value is `.default`; there is no
`auto` because the library has no browser user agent to choose a context shape.
Only elements carry the property; text nodes are paint-only and drop it.

```zig
const link = try doc.createElement(.span);
try link.setStyle(.{ .display = .inline_, .pointer = .pointer });
_ = try link.appendChild(try doc.createText("docs"));
```

`Window.pointerAt(col, row)` solves pending layout, hit-tests exactly like
`elementFromPoint` (paint order plus `overflow` clipping and `pointer-events`),
and returns the computed shape or `null` when no box contains the cell. The
computed value lives on the layout box (`LayoutBox.pointer`), so text and
anonymous boxes inherit it without a DOM walk on every mouse move.

The pointer is terminal-global state, not part of the cell grid. Enable
emission with `Options.pointer_shapes = true` or `surface.setPointerShapes(true)`,
record the shape with `surface.setPointer(shape)`, and let `Window.render`
write it before the frame:

```zig
surface.setPointerShapes(true);
_ = surface.setPointer(.text);
```

`Window.render` keeps a `pointer.State` and writes `OSC 22 ; <name> ST` only
when the shape changes; the initial `.default` writes nothing. A host that
composites several surfaces into one grid (the TUI workbench paints panes into a
single frame) must keep its own `ui.pointer.State` beside its writer instead of
letting sub-surfaces emit; it can still use each surface's `pointerAt`.

The names are the CSS cursor keywords standardized by kitty's pointer-shapes
protocol (`default`, `text`, `pointer`, `e-resize`, `ew-resize`, `nesw-resize`,
`vertical-text`, `zoom-in`, …). kitty (0.31+), Ghostty (1.0+), foot (1.12+) and
some xterm builds implement OSC 22; terminals without support ignore the
sequence, so the library does not probe. The protocol also accepts X11
cursor-font aliases for legacy xterm compatibility; this library only emits CSS
names. Reset with `.default` when the app stops owning the pointer; the TUI and
the examples do this on exit. Push/pop stacks and the protocol's support query
are not implemented.

## Flex layout

```zig
const bar = try doc.createElement(.div);
try bar.setStyle(.{
    .display = .flex,
    .gap = .{ .column = 1 },
    .padding = .all(1),
});
_ = try bar.appendChild(try doc.createText("left"));

const spacer = try doc.createElement(.div);
try spacer.setStyle(.{ .flex_grow = 1 });
_ = try bar.appendChild(spacer);

_ = try bar.appendChild(try doc.createText("right"));
```

Several flex tests are ported from
[Taffy](https://github.com/DioxusLabs/taffy)'s flexbox fixtures (MIT), adapted
to this library's unrounded cell geometry and content-box sizes.

`Style.margin` uses `Margin` rather than `Edges` so a side can be `.auto`.
Auto main-axis margins absorb free space in a flex line, and auto cross-axis
margins center an item; horizontal auto margins also center a definite-width
block in block flow. `Margin.all`, `Gap.all`, `ui.Margin` and `ui.Gap` are
exported for the common cases.

Width bounds are content-box constraints, like `width`:

```zig
const card = try doc.createElement(.div);
try card.setStyle(.{
    .width = .{ .cells = 20 },
    .min_width = .{ .cells = 12 },
    .max_width = .{ .percent = 80 },
});
```

`auto` leaves a side unconstrained, percentages resolve against the containing
block's content width, and `min_width` wins when both bounds conflict. The
bounds apply to block, inline-level and flex boxes, including flex base/target
main sizes and stretched column cross sizes. They do not add an automatic
min-content floor.

Flex limitations: there is no `min-height`/`max-height` or automatic
min-content floor, so shrunk items can overlap unless `overflow` clips them;
percentages are supported for sizes, `min_width`/`max_width` and `flex_basis`,
not gaps; baseline alignment uses the first text row and falls back to
flex-start under `wrap-reverse`; `position: fixed` resolves like `absolute`;
and there is no grid or z-index compositing. Text inside flex
items wraps at the item's resolved content width.

Scrolling is opt-in: `ui.ScrollView` handles arbitrary content on both axes
with a clipped viewport, translated content and optional proportional
scrollbars. `content_width` defaults to the viewport width, so existing
vertical-only callers are unchanged; horizontal scrolling is enabled by passing
a larger `content_width` and `horizontal_scrollbar`. There is no layout-level
`overflow: scroll`/`auto` on every element yet; that would move scroll state
into the box tree, clip automatically, paint scrollbars and add a wheel default
action.

A retained view that rebuilds its children can call `reconfigure(options)` on
the same `ScrollView` instead of re-running `init`, preserving the viewport,
scrollbar nodes and an active thumb drag. `vertical_visibility` /
`horizontal_visibility` mirror upstream `ScrollbarVisibility`
(`visible`/`auto`/`hidden`); `auto` bars can be shown with
`setScrollbarVisible(bool)`. `setScrollbarColors(track, thumb, hover, active)`
updates scrollbar paint without rebuilding nodes, and `handleWheel(event)`
lets an owner route a wheel event through the same clamp/notify path used by
the built-in listener. The scrollbar track owns pointer capture while dragging,
so keep the `ScrollView` struct at a stable address (heap-allocated or a
caller-owned field) for as long as its nodes are alive.

## Text wrapping and white space

Text is inline content and wraps at Unicode line-break opportunities unless its
style says otherwise. `white_space` is inherited from the containing box and
can be overridden on a text node:

```zig
const paragraph = try doc.createElement(.div);
try paragraph.setStyle(.{
    .width = .{ .cells = 40 },
    .white_space = .normal,      // the initial value
});
_ = try paragraph.appendChild(try doc.createText(
    "long prose wraps at spaces; supercalifragilisticexpialidocious overflows",
));

const chrome = try doc.createElement(.div);
try chrome.setStyle(.{
    .width = .{ .cells = 40 },
    .height = .{ .cells = 1 },
    .overflow = .hidden,
    .text_overflow = .ellipsis, // indicate horizontal overflow with …
    .white_space = .nowrap,      // collapse spaces, do not wrap
});
_ = try chrome.appendChild(try doc.createText("single-line label"));

const code = try doc.createElement(.div);
try code.setStyle(.{ .white_space = .pre }); // preserve spaces and newlines
_ = try code.appendChild(try doc.createText("  indented\n    block"));
```

Supported values: `normal`, `nowrap`, `pre`, `pre_wrap`, `pre_line` and
`break_spaces`. `word_break` (`normal`, `break_all`, `keep_all`, `break_word`)
and `overflow_wrap` (`normal`, `break_word`, `anywhere`) control whether an
unbreakable word may be split; the defaults let it overflow, matching CSS. A
word with no break opportunity is never silently truncated by the layout pass;
`overflow: hidden`/`clip` does the clipping. Set `text_overflow = .ellipsis`
on a clipping block to paint a trailing `…` when an inline line exceeds its
content width. The default is `.clip` and the property is not inherited.
The marker is display-only: text content, its intrinsic width, hit testing and
line wrapping are unchanged. Whole grapheme clusters and atomic inline items
are hidden to make room; the first item clips if there is no room for both
it and the marker. The terminal supports the right/end marker in its horizontal
left-to-right layout; bidirectional placement and custom marker strings are not
supported. `zig build example-wrap` compares clipping and ellipsis.

### Display width and grapheme clusters

Terminal cells are measured by the pure-Zig `text_width` module (Unicode 18.0.0
2-level paged tables and zero-allocation streaming UAX #29 segmentation). The policy
is the reference `wcwidth` one:
East Asian Wide and Fullwidth scalars take two cells, East Asian ambiguous
scalars stay narrow, combining and format scalars take none, and printable
scalars take one. Text is segmented into UAX #29 extended grapheme clusters, so
an accented letter, a regional-indicator flag, a variation-selector sequence and
an emoji ZWJ sequence each measure as one glyph with the width a terminal draws.

`ui.dom.defaultMeasureWidth`, `ui.text.width`, `Document.measureText`, layout,
paint and `ui.text.drawEllipsis` all use that measurement, so a document needs
no host callback for CJK or emoji. the `measure_width` window option remains an
override for a host that must paint with a different column rule; the code
editor passes its VS Code visible-column rule so cursor columns and painted
cells stay aligned. The default follows the reference library: ambiguous
scalars are narrow. A terminal configured to render them wide will disagree,
which is the same `wcwidth` ambiguity every terminal application faces.
`zig build example-cjk` exercises wrapping, clipping and ellipsis with CJK,
combining marks, flags and emoji.

Icon artwork is the one exception, and it is a separate measurement. Nerd
Fonts and Codicons map icons to private-use scalars (U+E000-F8FF and the plane
15/16 private-use areas), and the patched fonts paint the glyph at its em
size, two cells, while the reference `wcwidth` policy reports one ambiguous cell. `ui.text.iconWidth`
returns that wider cell budget; `ui.text.width` and layout keep the font's
one-cell advance so text does not shift.

`ui.Icon.create(parent, text, style)` creates the icon span: it measures the
text with `iconWidth` (two cells for Nerd Font private-use artwork), sets the
cell width and one-row height, and leaves color, background, underline and
placement to the caller. The node is a normal span, so it can be appended to a
`<button>` and made clickable with `addEventListener`. Change its paint with
`setStyleField`; a later `setStyle` replaces the inline style and would drop
the computed width.

Auto widths use rendered max-content width; block auto height grows by the
number of lines. Wrapped continuation lines are aligned independently by
`text_align`, trailing spaces hang, and tabs expand to the document tab size.
Text fragments and inline-element fragments are allocated in the box tree's
per-solve scratch arena, so they stay valid through paint and hit testing and
are released on the next solve. Incremental `layoutSubtree` calls keep that
scratch alive for clean boxes; if it crosses the 32 MB budget, the box tree
marks itself for a full rebuild, which replaces and resets the arena. The limit
is adjustable for tests with `BoxTree.setLayoutScratchLimit`.

The editor view keeps its own VS Code view-model soft wrapping; its line boxes
use `white_space = .pre` so the already-wrapped code text preserves spaces and
is not wrapped a second time. Single-line chrome (gutter, status bar, find,
suggest and hover rows, input boxes) uses `pre` explicitly.

Text measurement and painting are grapheme-cluster aware; line-break
opportunities still come from the UAX #14 tables rather than from the cluster
iterator. Remaining text limits: no bidi reordering, CSS `line-height`,
`text-indent`, `vertical-align` beyond the baseline approximation, or `<br>`;
forced breaks come from newlines under preserving modes. The UAX #14 tables
cover Unicode 17.0.0.

## Input boxes and rebuilt trees

`ui.InputBox` is a single-line editor for widget text fields:

```zig
var input = ui.InputBox.init(allocator);
defer input.deinit();
input.placeholder = "Find";
input.on_enter = onEnter;

const node = try input.build(doc, width); // focusable root
_ = try doc.root.?.appendChild(node);     // connect before focusing
_ = doc.focus(node);                      // focus/blur now sync input.focused
var event = ui.KeyEvent{ .key = .{ .text = "query" } };
_ = input.handleKey(&event);              // true when the input consumed it
```

It owns a UTF-8 buffer, a byte caret and an `(anchor, cursor)` selection. The
focused box positions the terminal’s native blinking bar at the insertion point.
The default `borderless = true` style is the dense one-row field: no frame and
all of `width` is text. Set `borderless = false` for the framed form control:
`width` then includes a one-cell border ring and one cell of horizontal padding
on each side (four cells in total), the control is three rows tall, and
`border_color`/`focus_border_color` draw the frame. `background` and
`focus_background` paint the field; the dense style uses the focus background
as its focus cue.
`placeholder` is shown while the value is empty. With
`placeholder_when_focused`, a focused empty box shows the placeholder with the cursor at its first column.
`build` installs focus/blur listeners, so focusing the built node sets
`input.focused` and blurring it clears the caret and drag state. Hosts that
paint before focusing may still seed `focused` directly; the document state wins
after the focus event.
The selection is rendered as a background/reverse run and replaces the caret
while non-empty:

```zig
input.select(.{ .start = 1, .end = 4 }); // select(null)/selectAll() selects all
const range = input.getSelection().?;    // normalized byte offsets
_ = input.isSelectionAtEnd();
try input.insertAtCursor("replacement"); // replaces the selection
```

Editing keys: text and bracketed paste insert (replacing the selection);
Backspace/Delete remove the selection, one codepoint, or one word with Ctrl or
Alt; Left/Right move by codepoint or word; Home/End; Shift extends the
selection; Ctrl+A selects all. Ctrl+Z undoes, Ctrl+Y (and Ctrl+Shift+Z when the
terminal reports it) redoes. Up/Down, Tab, PageUp/PageDown and Insert are left
to the host. Enter and Escape call `on_enter`/`on_escape`.

The host provides clipboard access. Ctrl+C and Ctrl+X call `on_copy` when
supplied, and Ctrl+V calls `on_paste`. A terminal host can deliver copied
text with OSC 52.

```zig
input.callback_context = self;
input.on_copy = onCopy; // fn (?*anyopaque, []const u8) void
input.on_paste = onPaste; // fn (?*anyopaque) ?[]const u8
```

The host sets `Document.copy_support` to its window's clipboard writer and
optional flash feedback (scheduler, repaint callback and colors). A directly
hosted input can bind the same support through `InputBox.copy_support`.
`Document.selection_clipboard` can override the writer for a document.
Inputs and selectable rows snapshot the copied range and
repaint for 150 ms. Custom views can use `SelectionFlash.start` with their own
range projection. Keep the effect at a stable address and call `cancel` before
disposing its owner.

A left click places the caret, a held-button drag selects (Shift-click extends),
and dragging past an edge scrolls the window. The visible window follows the
caret; a horizontal wheel (`delta_x`, including Shift+wheel) or
`scrollBy(doc, cells)` scrolls it manually and is re-armed by the next edit.
`selection_background`/`selection_foreground` theme the selection (reverse video
when no background is set). `setEnabled(false)`/`disable()` makes the box
non-focusable, dim and keyless; `enable()` restores it.

A parent owns its children. `const child = parent.removeChild(node)` returns
a strong reference. Pair it with `defer child.release()`, even if you later
insert it elsewhere. Newly created nodes are adopted on first insertion.
Call `remove()` to discard an unused new node. Use `const saved = node.retain()` and
`defer saved.release()` to hold an independent reference across a removal
or `clearChildren()`. Removing the last owner frees the node and its local
storage. `Document.clear()` and `Document.deinit()` invalidate every node,
including retained references. Release owner references before teardown.
Listener contexts
must stay alive until the owner unregisters them or stops dispatching events.

There is no double-click word selection (terminal reports carry no click
counts), no grapheme/IME segmentation (selection is codepoint based), and no
scrollbar, validation message or browser action bar; hover, history and
validation remain host concerns.

A view that rebuilds its tree every frame can reuse the same document and the
renderer's previous grid: `Document.clear()` drops the arena, root and focus
pointer while keeping the viewport and arena capacity. Build a new root and
call `setRoot`. To forward an already decoded event and inspect whether a
listener consumed it, use `Document.dispatchEvent(&event)`; it resets
`default_prevented` and `propagation_stopped` before dispatch.

## Checkboxes

`ui.Checkbox.create(parent, options)` mounts a real `<input type="checkbox">`.
The DOM input keeps Space/click activation, focus, `input`/`change` events and
disabled state; the control supplies the terminal artwork and shared creation
options (`checked`, `disabled`, `theme`, `title`, `style` and `change`).
`Theme` defaults to the Nerd Font glyphs (`U+F0135` checked, `U+F0131`
unchecked); pass `ui.Checkbox.plain_theme` for the `☑`/`☐` text fallback. The
settings toggle and Markdown preview resolve their theme through the icon
presenter. Use `ui.Checkbox.createDetached` when the owner mounts the node
later, as a Markdown span does.

## Modal dialogs

`ui.Dialog` is a host-composited modal confirmation. It is useful when a view
already owns a `CellGrid` instead of a `Window` and needs a blocking choice:

```zig
const dialog = try ui.Dialog.init(allocator, message, detail, &.{
    "Save", "Don't Save", "Cancel",
});
defer dialog.deinit();

// Per frame, after the host content:
dialog.render(&frame.next);

// Route every key/mouse event to the dialog while it is open.
switch (dialog.handleKey(&key_event)) {
    .none => {},
    .activate => |index| resolve(index),
    .cancel => resolve_cancel(),
}
if (dialog.handleMouse(&mouse_event)) |index| resolve(index);
```

The first button is the primary action and starts focused. Tab/Shift-Tab,
Left/Right and Up/Down wrap the focus; Enter or Space activates it and Escape
reports `.cancel`. A mouse press focuses a button and the matching release over
the same button activates it; clicks elsewhere are swallowed. The dialog is
centered and sized from the text, clamped to the grid. When the grid is too
short for the stacked-button layout it puts the buttons on one row and drops
the icon and blank separators. `render` sets `layout` and the `buttonRect`
rectangles for hosts/tests that need the active geometry. Colors and the
warning glyph are terminal defaults; the host supplies the text and labels, so
the same widget serves VS Code-style save confirmations and other messages.

## Native context menus

`ui.ContextMenu` is a host-composited popup modeled on VS Code's native
context-menu API (`base/parts/contextmenu/common/contextmenu.ts` and
`NativeContextMenuService`), not on the browser `Menu` widget. It is not a DOM
node and does not participate in `Document` focus or event dispatch. The host
renders it after the rest of the frame and routes key/mouse events to it while
it is open, exactly like `Dialog`.

```zig
const submenu = [_]ui.ContextMenuItem{
    .{ .label = "View as List", .type = .checkbox, .checked = true },
    .{ .label = "View as Tree" },
    .{ .type = .separator },
    .{ .label = "Sort by Name" },
};
const items = [_]ui.ContextMenuItem{
    .{ .label = "View as Tree" },
    .{ .label = "View & Sort", .type = .submenu, .submenu = &submenu },
    .{ .type = .separator },
    .{
        .label = "Pull",
        .accelerator = "Ctrl+P",
        .click = .{ .context = self, .callback = onPull },
    },
};

const menu = try ui.contextmenu.popup(allocator, &items, .{
    .x = button_x,
    .y = button_y + 1,
    .positioning_item = null,
}, .{ .context = self, .callback = onHide });
defer menu.deinit();

// Per frame, after the scene:
menu.renderWithBorderCapabilities(&frame.next, cell_border_caps);

// While `menu.isOpen()`, route every key/mouse event to it and do not
// dispatch to the UI underneath.
_ = menu.handleKey(&key_event);
_ = menu.handleMouse(&mouse_event);
```

The API mirrors the native fields:

| VS Code | `ui` |
|---|---|
| `label?` | `label` |
| `type?: normal \| separator \| submenu \| checkbox \| radio` | `type = .normal/.separator/.submenu/.checkbox/.radio` |
| `accelerator?` | `accelerator` (display only) |
| `enabled?`, `visible?` | `enabled`, `visible` (default `true`) |
| `checked?` | `checked` |
| `click?: (event) => void` | `click: ?ClickHandler { context, callback }` |
| `submenu?` | `submenu: []const ContextMenuItem` |
| `IPopupOptions.x/y/positioningItem` | `x`, `y`, `positioning_item` |
| `IDelegate.getAnchor()` element/`IAnchor` | `anchor: ?Anchor`, `anchor_alignment`, `anchor_position`, `anchor_axis` |
| `popup(items, options?, onHide?)` | `contextmenu.popup(allocator, items, options, onHide)` |

`ClickHandler` and `OnHide` are the Zig stand-ins for JavaScript closures:
they carry the captured `context` pointer. The returned `*ContextMenu` is the
terminal substitute for the native menu window.

A rect anchor (`Anchor { x, y, width, height }`) positions the popup with the
browser context view's `layout2d` rules and takes precedence over `x`/`y` and
`positioning_item`: `anchor_position` prefers `.below` or `.above`,
`anchor_axis` `.vertical` or `.horizontal` (beside the anchor), and
`anchor_alignment` aligns the popup's `.left` or `.right` edge to the matching
anchor edge. When the preferred side does not fit, the popup flips to the other
side and clamps to the host grid.

Normalization removes `visible == false` items, trims/collapses separators and
drops empty submenus; a menu with no surviving root rows returns
`error.EmptyContextMenu`. `x`/`y` are terminal cells (null anchors at 0,0)
and `positioning_item` indexes the cleaned root rows. Direction keys skip
separators and disabled items and
wrap; Home/End and PageUp/PageDown move within the window; Right/Enter opens a
submenu; Left/Escape closes one level; Escape at the root dismisses. Hover
focuses rows and opens submenus, a press followed by a release on the same item
activates it, a click outside dismisses, and the wheel scrolls a tall menu.
Rounded borders, a check/radio gutter, right-aligned accelerators, dim
disabled entries and a selected-row background are painted into the host grid.
Activation closes the menu, runs `on_hide`, then calls the item's `click` with
the modifier event.

`on_hide` also runs for Escape and outside-click dismissal; `deinit` does
not fire it, so call `close` first when the host needs the callback. The menu
does not toggle checks automatically and accelerators are not registered as
keys. OS
mnemonics/type-ahead, native animations/shadows, accessibility and the submenu
delay timer are omitted; a hover submenu opens immediately.

For examples and other `Window` hosts, `Window.renderWithOverlay` paints the
menu after the tree and before ANSI encoding:

```zig
try surface.renderWithOverlay(writer, .{}, .{
    .context = menu,
    .paint = paintMenu,
});
```

## Benchmarks and stress tests

```sh
zig build ui-test
zig build ui-stress                     # filtered stress-only run
zig build ui-bench -Dbench-args="--runs 5 --iterations 20 --markdown"
zig build ui-bench -Doptimize=ReleaseFast -Dbench-args="--runs 5 --markdown"
zig build ui-bench -Doptimize=ReleaseFast -Dbench-args="--allocated --runs 3 --markdown"
zig build ui-bench -Dbench-args="--only scroll,editor --profile editor --seconds 10 --iterations 200000"
zig build ui-bench -Doptimize=ReleaseFast \
  -Dbench-args="--runs 5 --iterations 20 --markdown --report /tmp/ui-bench-report.md"
# From the repository root: filtered stress tests + timing/allocation report.
scripts/ui-stress-report.sh /tmp/ui-stress-report
# Compare with the committed CI baseline; exits non-zero on a regression.
scripts/bench-regression.sh
# Record a candidate baseline (the committed file is recorded by CI).
scripts/bench-baseline.sh /tmp/ui-baseline.jsonl
```

The scenario shape follows TermDOM's `bench/` suite (scenarios, medians, an
allocation mode and a markdown table), adapted to native Zig. TermDOM warms up
because V8 runs interpreted/optimizing tiers; Zig has no equivalent, so **no
iteration is discarded and there is no `--warmup` option**. Every sample is
reported; the runner prints the first iteration separately from the
min/p50/p90/p99/max distribution. The `Linux (tests)` CI job runs this
script and publishes the assembled markdown in the job summary and as the
`ui-stress-report` artifact.

### Committed benchmark baseline and CI regression gate

`bench/baseline.jsonl` is a committed baseline recorded on the `ubuntu-24.04`
CI runner with `--allocated --runs 7 --iterations 20`. The `UI benchmark
regression` step extracts the revision that last updated that file and
measures its UI benchmarks on the same runner as the candidate. It then runs
`scripts/bench-regression.sh` against those fresh reference measurements and
fails when a measurement regresses:

- median timing above the baseline by more than 50 %, after a 10 µs absolute
  floor (tiny scenarios are dominated by scheduling noise);
- requested bytes above the baseline by more than 5 % (the counting allocator
  is deterministic on the recorded host; a baseline of 0 bytes fails on any new
  allocation);
- a baseline measurement that is missing from the run (a removed or renamed
  benchmark must update the baseline). Measurements that are new in the run
  are listed but not gated until the baseline is refreshed.

GitHub's `ubuntu-24.04` fleet is heterogeneous: timing differences between
clouds and CPUs vary by workload, so CI measures both revisions on one runner.
The suite also includes a
`calibration: fixed integer workload` scenario that does not touch the `ui`
library. Before applying the timing limit, the check multiplies every recorded
median by `current_calibration / recorded_calibration` to account for changes
in CPU speed between measurements. Allocation counts are never scaled. The
job publishes the reference revision, reference measurements, calibration
factor, markdown report and candidate JSON measurements.

The timing limits are intentionally generous: runner noise must not fail
unrelated pull requests, while algorithmic regressions and accidental
whole-document work are still caught.

The committed file is recorded by CI, never by a developer machine, and serves
as the historical snapshot and reference revision marker:

- Run the **Benchmark baseline** workflow from the Actions UI. It records the
  file, verifies it with a second run, and uploads the `ui-bench-baseline`
  artifact. Download it and commit `ui/bench/baseline.jsonl`.
- Alternatively, push to the reserved `benchmark-baseline` branch. That
  workflow run records, verifies and commits the file back to the branch;
  regular CI ignores the branch so recording does not start the full matrix.
  The branch is only a scratch recording branch; copy the file into the real
  change and delete the branch.

Refresh the baseline only for an intentional change (a new benchmark label, an
allocation change whose cost was reviewed, a Zig or runner upgrade), and say
why in the commit. Record the command, build mode, host and Zig version in the
file's header. `bench-open` is not part of this gate: its default fixture
(`src/tui/app.zig`) changes with unrelated work and its output is diagnostic
text rather than a stable per-label measurement.

Scenarios cover startup/first paint, DOM/box derivation of 5k spans, class
toggle rebuilds, retained one-row scroll, retained editor line edits, wrapped
paragraphs (including CJK/emoji), nested flex cards, cell-border frames, ANSI
encode/diff at each colour depth, focus/hover/hit-test interaction, and the
calibration workload used to normalise timings across runners. Each scenario
does a cheap correctness check after every step, so a broken fast path cannot
look fast.

- `--runs N` repeats each scenario; `--iterations N` is the step count per run.
- `--only` selects scenarios; `--markdown`/`--json` choose the output.
- `--allocated` swaps in a counting allocator and reports bytes requested per
  step, independent of the timing samples.
- `--write-baseline FILE` stores the medians as JSONL with a metadata header;
  `--baseline FILE` compares against that file.
- `--check` fails the run on a regression. `--max-regression PCT`,
  `--max-alloc-regression PCT` and `--regression-floor-us US` override the
  defaults (50 %, 5 % and 10 µs). A check requires `--allocated` and a baseline
  recorded with it, including the calibration scenario. The committed baseline
  is host-specific: a check refuses a baseline recorded on another host (record
  a local baseline with the script below if you want to compare on a developer
  machine).
- `--report FILE` writes the same benchmark table as a self-contained markdown
  report, including build/host metadata, the check result and violations. CI
  uses this for the `UI stress and report` and `UI benchmark regression` steps.
- `--profile NAME --seconds N` keeps one scenario running for an external
  profiler. It prints the PID; use `sample <pid> N` on macOS or
  `perf record -g` on Linux.

`ui/tests/stress.zig` adds bounded stress cases to `zig build test`: large document
solve/paint, a retained scroll window, deep nesting, a many-line wrapped
paragraph, a bordered frame + frame diff, focus/hit-test traversal and repeated
class toggles. The heavier sizes are opt-in through the benchmark.

## Tests

```sh
zig build ui-test
```

The root repository's `zig build test` also runs `ui/tests/tests.zig`, so the library
tests stay part of the main suite. The text suite includes the checked-in UAX
#14 conformance subset and the VS Code-derived wrapping cases (tabs, wide
cells, CJK/Kinsoku, punctuation and `keepAll`).
