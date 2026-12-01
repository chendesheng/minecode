# DOM view conversion guide

Status: working notes for the migration described in
[dom-widget-migration-plan.md](dom-widget-migration-plan.md). This file is for
converting a view whose body is still painted with `grid.put*`/`drawText` into
a `ui` DOM subtree, without changing view-model, input, selection or hit-test
ownership.

## What stays where

- The ported owner keeps its model, range map, selection/focus/hover, scrolling,
  hit testing, commands and events. Do not move that state into the widget.
- Only the row/text surface becomes DOM. The terminal adapter may still use
  cells for focus/caret placement and for host-level blits.
- Do not add a render-time scan for work. Render consumes state that events,
  commands and mouse handlers already updated.
- Do not add `rebuild`/`resize` view methods. The upstream `render` path is
  kept; its body builds DOM instead of cells.

## Reference implementations

- Explorer rows in `src/vs/workbench/contrib/files/browser/views/explorerView.zig`
  (`renderDomBody`, `explorerDomRenderer`): per-view `ui.Surface`, a
  `ui.ScrollView`, absolute row nodes with a row template, sticky rows in an
  overlay, `surface.paintFrame()` then `grid.blit(...)`.
- Source Control rows in `src/vs/workbench/contrib/scm/browser/scmViewPane.zig`
  and Extensions in `.../extensions/browser/extensionsViews.zig`: retained
  `ListView.renderDom` with the `list.DomRenderer` template contract.
- Retained part chrome in
  `src/vs/workbench/browser/parts/activitybar/activitybarPart.zig`
  (`renderDom`): builds nodes once under the part container; a dirty bit plus
  model/theme/viewport changes rebuilds only when needed.
- Overlay DOM in `src/vs/workbench/browser/parts/editor/breadcrumbsPicker.zig`
  and `editorDropTarget.zig`: popup/ghost nodes are absolutely positioned in
  the window overlay document. Context menus and confirm dialogs are
  deliberately not DOM (native surfaces upstream) and stay cell widgets.

## Shared body helper

`src/vs/base/browser/ui/domViewSurface.zig` owns the per-view surface
lifecycle:

```zig
dom_body: ?domViewSurface.BodySurface = null,

fn bodySurface(self: *View) *domViewSurface.BodySurface {
    if (self.dom_body == null) self.dom_body = domViewSurface.BodySurface.init(self.allocator);
    return &self.dom_body.?;
}

// inside render, after the body rect is known:
if (try self.bodySurface().begin(width, height, background)) |doc| {
    self.buildBodyDom(doc, rows) catch |err| { ... };
    try self.bodySurface().finish(grid, x, y, width, height);
}
```

`begin` clears the document and installs a full-body root with the background.
`finish` paints the surface and blits it into the host grid at the body rect.
`doc.setRoot` already happened in `begin`; build under `doc.root.?`.
Register view CSS sheets on `surface.document()` after the first `begin` (or
after every `begin`; `Sheet.base` overwrites in place). `deinit` the helper in
the view's `deinit`.

## Building rows

For one-cell list/tree rows:

```zig
const row = try doc.createElement(.div);
row.setStyle(.{
    .position = .absolute,
    .left = .{ .cells = 0 },
    .top = .{ .cells = @floatFromInt(content_top) },
    .width = .{ .cells = @floatFromInt(content_width) },
    .height = .{ .cells = 1 },
    .overflow = .hidden,
    .display = .flex,
    .align_items = .center,
    .background = if (selected) selection_color else null,
});
_ = try content.appendChild(row);
```

- Text is a `span` element with an absolute position and a text child. Text
  nodes cannot be positioned themselves:

```zig
const span = try doc.createElement(.span);
span.setStyle(.{ .position = .absolute, .left = .{ .cells = left }, .top = .{ .cells = 0 }, .height = .{ .cells = 1 }, .white_space = .nowrap, .overflow = .hidden, .pointer = .pointer });
const text = try doc.createText(value);
text.setStyle(.{ .color = fg, .bold = bold, .dim = dim });
_ = try span.appendChild(text);
_ = try row.appendChild(span);
```

- Classes are integer IDs from a `_css.zig` sheet. Port upstream `.css` by hand
  when its rules matter; use a free `u16` block from `docs/css.md`, add the
  file beside the upstream CSS (`..._css.zig`), and register the sheet on the
  surface document. Inline `Style` is for computed geometry and colors that
  cannot be a class rule.
- Indent guides, twisties, icons and labels are text spans. Clip the row with
  `overflow = .hidden`; `white_space = .nowrap`; append `…` when truncating.
- Selection/focus/hover paint row backgrounds and text colors from the state
  the owner already has. Do not recompute selection from the DOM.
- Sticky rows are a second overlay container appended after the scroll view,
  with absolute rows at `top = node.position`; keep their `sticky` details.
- A scrollable body uses `ui.ScrollView` (the Explorer pattern): it reserves
  the bar column and translates content; rows are positioned in content
  coordinates. The view's own wheel/range-map input keeps working.

## Removing the cell path

- Delete the `grid.put*`/`drawText` calls from the normal `render` path. Helpers
  used only by the cell path must go too (no dead `drawText` at the end of the
  file).
- Keep temporary cell helpers only when a host still calls them for a documented
  cell exception (terminal emulator, kitty images, cell-border frames).
- If a row renderer is also used by tests, update the tests to read
  `Surface.grid()`/`grid.rowText` after `render`, not the removed `Row` painter.

## Tests and verification

- Existing view tests should keep passing and read the composited frame; this
  proves the DOM output is identical.
- Add an assertion for at least one structure/text/focus/hover/pointer
  transition in the view's existing test file.
- Run `zig build` for compile checks. Do not edit shared files
  (`docs/*.md`, `build.zig`, `src/tests.zig`, `src/tui/*`) unless the task says
  so; report the needed registration instead.
