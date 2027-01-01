# Style declarations, class IDs and the document stylesheet

Status: implemented in `ui/` and the first editor ports.

This document describes the CSS-like layer of the terminal UI library. It is
deliberately **not** a CSS implementation: there is no parser, no selector
matching, no specificity, no `!important`, no custom properties and no
generator. It keeps the three things the port needs:

1. style fields inherit from parent elements,
2. a class is a style record, merged in order,
3. an editor CSS file can be ported by hand to a sibling `*_css.zig` file.

## Declarations and computed styles

`ui.Style` is an **authored declaration**. Every field is optional; `null`
means "not specified".

`ui.ComputedStyle` is the resolved value a layout box carries. It has the same
field names with concrete defaults. Resolution uses CSS property inheritance,
not "inherit everything":

- **Inherited (computed):** `text_align`, `visibility`, `white_space`,
  `word_break`, `overflow_wrap`, `pointer`.
- **Terminal used value:** `user_select` defaults to `.none`; `.text` opts an
  element and its unset descendants in to native read-only text selection.
  Explicit `.none` opts a subtree out (buttons, toolbars, editor text).
- **Inherited (paint pass):** `color`, `bold`, `italic`, `underline`,
  `underline_style`, `strikethrough`, `dim`, `reverse`.
- **Not inherited:** `display`, position/offsets, sizes/bounds, margin, padding,
  border, background, overflow, `text_overflow`, flex properties, gap, order,
  z-index and translations.

Paint properties stay declarations in `ComputedStyle`; the painter inherits
them down the live box chain. This keeps hover overlays composable: a hover
color on an ancestor still reaches a child that did not declare its own color.
An explicit `false` clears an inherited paint attribute. `background` is never
inherited.

Initial values are the previous `Style` defaults. The default `display`
depends on the tag. Headings, paragraphs, preformatted blocks, lists,
blockquotes, rules and disclosures use `.block`. Each `li` uses `.list_item`.
Setting it to `.block` suppresses its generated marker. Table, section, row
and cell elements use `.table`, `.table_row_group`, `.table_row` and
`.table_cell`. Text formatting tags, anchors, images and `br` remain inline.
`Node.resolveStyle` applies terminal user-agent defaults before authored
classes and inline declarations. These include bold headings and header
cells, preserved whitespace in `pre`, and horizontal padding in `kbd`,
`th` and `td`. The first `summary` in a `details` reserves two cells for its
triangle and spacing. The box tree skips the other children while the
`open` attribute is absent. Their DOM nodes and authored styles are retained.
The terminal default for `border_style` is `single` (a deviation from CSS `none`).

CSS Display blockification follows the box derivation: an inline-level child of
a flex container, and an absolutely positioned inline box, is laid out as a
block container, so its text and inline children form one inline formatting
context. A plain `span` line inside a block is therefore the browser's inline
model: each fragment keeps its own background, border and hit target, and the
container's `white-space` decides whether the line wraps. `text-overflow:
ellipsis` belongs to the clipping block (`overflow: hidden`); it records one
display-only marker per horizontally overflowing inline line and never changes
the DOM text. Single-row chrome uses `white-space: pre`; wrapping content uses
`normal`, `pre-wrap`, `pre-line` or `break-spaces`.

Cascade order for one element:

1. initial values,
2. inherited values from the parent computed style,
3. class declarations in list order (later classes win),
4. the inline declaration (`Node.setStyle`),
5. at paint time, the same paint declarations; hover overlays last. A hover
   `visibility` declaration also applies to the hovered element's descendants,
   which is how the port expresses an upstream `.parent:hover .child` rule
   without a selector engine.

`display: contents` generates no box. Its computed layout/text/pointer values
are threaded to descendants; its inherited paint declarations are carried in a
paint delta on descendant boxes. A `display: contents` element has no hit target
of its own, so hover styling on it is not applied.

## Class IDs and the document stylesheet

Class names are integers. The document owns an **array-backed** stylesheet:

```zig
const Class = enum(u16) {
    panel = 0,
    selected = 1,
};

const styles = [_]ui.Style{
    .{ .padding = ui.EdgeDecl.all(1), .color = fg },
    .{ .background = selection, .bold = true },
};

try doc.registerSheet(.{ .base = 0, .styles = &styles });

const panel = try doc.createElement(.div);
try panel.setClasses(&.{ Class.panel, Class.selected });
```

- `Document.class_styles` stores packed declarations and precomputed masks
  in two dense arrays indexed by class ID.
- `Document.registerSheet(Sheet)` copies a batch into the array. Without a
  `base` it appends; with a `base` it grows with empty declarations and
  overwrites that range in place (theme re-registration). `Document.addStyle`
  appends one declaration and returns its ID.
- `Node.addClass`, `setClasses`, `removeClass`, `toggleClass` and `hasClass`
  accept any integer or enum name and never take a style record.
- `Document.clear()` keeps registered styles; `Document.deinit()` frees them.
- Out-of-range or unregistered IDs are ignored, like a class with no rule.
- `ui.css.mergeClasses(&doc.class_styles, classes)` returns the merged
  declaration; `Document.mergedClassStyle` is the convenience form.
- Per-side `EdgeDecl`/`MarginDecl`/`GapDecl` declarations let one class set
  `padding-left` without resetting another class's `padding-top`.

## Porting a VSCode CSS file

A port is **hand-written**. There is no `.css` reader and no generator. Put the
file next to its upstream CSS, with `_css.zig` appended to the basename:

```text
vscode/src/vs/editor/browser/viewParts/blockDecorations/blockDecorations.css
src/vs/editor/browser/viewParts/blockDecorations/blockDecorations_css.zig
```

Shape of a port:

```zig
// Port of `.../viewLines.css`.
const ui = @import("ui");

pub const base: u16 = 0x0010;

pub const Class = enum(u16) {
    view_lines = base,
    view_line = base + 1,
};

const styles = [_]ui.Style{
    .{ .white_space = .nowrap },
    .{ .position = .absolute, .width = .{ .percent = 100 } },
};

pub const sheet = ui.css.Sheet{ .base = base, .styles = &styles };
```

Rules:

- Class enum variants use Zig `snake_case`; the literal CSS class name belongs in
  a comment. Enum values must be `base + index`, matching the `styles` array.
- The editor, editor contributions, workbench and lazy views share a
  document. Assign disjoint blocks by hand. Add each sheet to the range
  test in `src/vs/workbench/browser/workbenchCss.zig` in the order below.
  The test checks every enum value and the full size of each sheet.
  The December 17 review found 45 distinct ranges in 49 tracked
  `*_css.zig` files. Both folding imports refer to the margin sheet.
  Linked editing, Unicode highlighting and the multi-diff file list
  use no class IDs, as described below.

  | file | base | classes |
  | --- | --- | --- |
  | `blockDecorations.css` | `0x0000` | container, block |
  | `viewLines.css` (structural) | `0x0010` | view-lines, view-line |
  | `overlayWidgets.css` | `0x0020` | overlayWidgets |
  | `sash.css` | `0x0030` | sash, vertical, horizontal, vertical/horizontal minimum/maximum, disabled |
  | `folding.css` | `0x0040` | codicon-folding, codicon-folding-collapsed, alwaysShowFoldIcons |
  | `gridview.css` | `0x0050` | monaco-grid-view |
  | `splitview.css` | `0x0060` | split-view-view, hidden view |
  | `editorgroupview.css` | `0x0070` | editor-group-container, title, editor-instance, empty editor container, grid-view-container, editor group watermark and shortcut rows |
  | `editor.css` (viewport) | `0x0080` | monaco-editor, overflow-guard |
  | `searchview.css` | `0x0090`–`0x00a3` | search-view, search-widgets-container, search-widget, search/replace containers, query details, file types and the DOM result rows (folder/file/line matches, replace preview, find-in-file match) |
  | `searchEditor.css` | `0x00a8`–`0x00aa` | search-editor, context line input and toggle |
  | `scm.css` | `0x00b0` | commit input and split action button, Graph labels and badges |
  | Workbench `style.css` | `0x00c0` | main container, platform and modal-dialog visibility classes |
  | Workbench `part.css` | `0x00d0` | part containers, main window part names and position classes |
  | Diff editor `style.css` | `0x00e0` | diagonal fill for alignment gaps, unchanged-region row, fold glyph pointer, drag controls, center label, Show all button, compact placeholder and breadcrumbs |
  | `codelensWidget.css` | `0x00f0` | one-row CodeLens content and clickable command links |
  | `zoneWidget.css` | `0x0100` | model-anchored zone widget and frame container |
  | `peekViewWidget.css` | `0x0110` | peek header, title, actions and body |
  | Multi-diff editor `style.css` | `0x0120` | file header, disclosure, labels, actions, keyboard focus and binary placeholder |
  | Base `hoverWidget.css` | `0x0130` | common hover container and clipped content; native cell scrollbar |
  | Editor `hover.css` | `0x0140` | themed editor hover, focus border, verbosity and copy controls; registered on the native document at theme changes |
  | `lightBulbWidget.css` | `0x0150` | centered one-cell code action control and normal, preferred and AI theme colors; icon fonts and pseudo-elements are omitted |
  | `messageController.css` | `0x0160` | model-anchored inline message and themed cell border; pixel triangle and animation are omitted |
  | `gotoErrorWidget.css` | `0x0170` | marker-navigation message, stale state, details and related-location links; cell insets replace pixel padding |
  | `parameterHints.css` | `0x0180` | signature and overload controls, highlighted active parameter, themed border; cell sizing replaces pixel metrics |
  | `renameWidget.css` | `0x0190` | editor-anchored input and preview label; shared terminal InputBox replaces the browser input element |
  | Explorer `explorerviewlet.css` | `0x01a0` | flex Explorer rows, clipping, twistie/icon/label widths; opacity, ellipsis and descendant selectors are omitted. Registered by the Explorer surface, not the editor |
  | Extensions `extensionsViewlet.css`/`extension.css` | `0x01b0` | three-cell extension row, details column, header/footer and clipped labels; pixel metrics, codicons and hover transitions are omitted. Registered by the Extensions list surface |
  | Base list `list.css` | `0x01c0` | row/list relative/absolute layout and clipping; selectors, box-sizing, cursor/touch-action and scrollbar z-index are omitted. Registered by the DOM `ListView` |
  | Base tree `tree.css` | `0x01d0` | flex tree row, `.monaco-tl-indent` / `.indent-guide` (1px left CSS border in GUI mode), twistie and contents clipping; descendant selectors, ::before codicons, pixel indentation and overlay z-index are omitted. Registered by the Explorer and tree surfaces |
  | Quick input `quickInput.css` | `0x01e0` | Flex rows with checkboxes, theme or file icons, labels, descriptions, keybindings, separators and actions. The count badge, OK button and description hover use single-row labels. Cell geometry and text ellipsis replace pixel sizing. Opacity, corner radii and selectors are omitted. Registered by the quick pick surface |
  | Settings `settingsEditor2.css` | `0x01f0` | Centered search action icons, the underlined Clear Filters link, row backgrounds, group titles, setting names, descriptions and the current-scope modified border. The row container uses the UI hover style for its descendant chain. The Settings pane registers the sheet on its own surface and measures wrapped text in cells. |
  | Workbench `modalEditorPart.css` | `0x0200` | One-row header, clipped bold title and actions. The full-window modal block stacks at 2540 and uses cell dimming for the translucent background. Shadows, radii and transitions are omitted. |
  | Diff editor `components/accessibleDiffViewer.css` | `0x0210` | Review rows, summary, line numbers, change markers and close action. Positioned cell rows replace the CSS table. The terminal omits browser text selection, shadows, icon font metrics and selectors. |
  | Suggest `contrib/suggest/browser/media/suggest.css` | `0x0220`–`0x024a` | List rows, label matches, inline details, hover chevron, status actions and details overlay. Explicit classes replace selectors and pseudo-elements. Pixel padding maps to cells. Sub-cell borders, opacity, shadows and radii are omitted. |
  | `placeholderText.css` | `0x0250` | Empty editor overlay with one line of text. |
  | `middleScroll.css` | `0x0251` | One-cell scroll origin. |
  | `dnd.css` | `0x0252` | Dotted insertion indicator in one cell. |
  | `floatingMenu.css` | `0x0253`–`0x0256` | EditorContent actions in a single row, with a primary action and optional shortcut labels. |
  | `bannerController.css` | `0x0257`–`0x0258` | Unicode warning, disable action and close control. |
  | `colorPicker.css` | `0x0260`–`0x0268` | Header, swatches, close action, grid, strips and insert button. Cell backgrounds replace canvas gradients. |
  | Workbench `paneviewlet.css` | `0x0270`–`0x0276` | Pane headers, twisties, title and actions. One-row flex layout uses terminal cell widths. |
  | Workbench `editordroptarget.css` | `0x0280` | The viewport drop preview and drag image share z-index 10000 and inherited `pointer-events: none` so their labels cannot intercept a drop. Cell geometry replaces percentage sizing, transitions and opacity. |
  | Editor `dropOrPasteInto/browser/postEditWidget.css` | `0x0290`–`0x0291` | A one-cell insert button uses the button foreground, background and hover colors. The terminal omits pixel padding, margins, borders, rounding and shadow. |
  | Workbench `views.css` | `0x02a0`–`0x02a7` | Filter row, label, InputBox holder, controls, count badge and More Filters button. The button uses a bold checked state and reverse video for keyboard focus. The badge hides below 50 columns or when it would crowd out the input. The panel supplies cell bounds and theme colors. |
  | Workbench `simpleFindWidget.css` | `0x02b0`–`0x02b7` | Find overlay wrapper, one-row bar, input holder, controls, disabled state and resize sash. Display:none replaces visibility transitions; the shared InputBox replaces the browser input; theme colors and widths are applied inline in cells. Registered by `SimpleFindWidget` on mount, like the search view sheets. |
  | `gotoSymbol/.../referencesWidget.css` | `0x02c0`–`0x02cb` | Peek reference body: message, split preview editor and reference tree regions; file row, count badge, reference preview, match highlight and one-cell split sash. Themed colors are resolved inline at the widget boundary; selectors, CSS variables, pixel line-height and high-contrast selector variants are omitted. |
  | Notifications `notificationsList.css` | `0x02d0`–`0x02e3` | Row container, details/main rows, source, message links, native primary buttons, progress bar and toolbar/button classes; cell geometry replaces flex layout, pixel padding, hover/focus selectors and opacities. |
  | Notifications `notificationsActions.css` | `0x0300`–`0x0301` | Action-item and action-label records used by toolbar and header buttons; cell spacing replaces margins and `:first-child`. |
  | Notifications `notificationsCenter.css` | `0x0310`–`0x0315` | Center header, title, toolbar and notification-position classes; explicit cell geometry replaces flex layout, uppercase text, borders and shadows. |
  | Extensions `extensionEditor.css` | `0x0320`–`0x032b` | Detail header, icon, title, subtitle entries, action area and navbar. Cells replace pixel sizing, fonts and radii. Explicit classes, uppercase labels and theme colors replace selectors, text transforms and CSS variables. |
  | Markdown `markdown_css.zig` | `0x0330`–`0x033d` | Semantic Markdown preview/hover blocks: body, headings, paragraphs, code blocks, blockquotes, lists, task items, links, tables and Mermaid zoom wrappers/controls. The builder applies `body.wordWrap pre` directly to `pre` when wrapping is enabled. |
  | Testing `testing.css` | 0x0340–0x0343 | Test Explorer labels, descriptions, action buttons and guides. Cells replace pixel margins and transforms. Hover and focus select the visible actions without animations. |
  | Base `keybindingLabel.css` | `0x0350`–`0x0353` | Quick input uses centered keys, a one-cell gap and a separate chord spacer. Cell padding and gaps replace pixel margins and first/last-child selectors. The terminal omits borders, rounding, font sizing and shadows. |

  The `linkedEditing.css` and `unicodeHighlighter.css` rules apply to
  model decoration classes during line painting. They keep their upstream
  class names and use no DOM class IDs. Alpha blends with the existing
  cell background. An underline represents the Unicode outline.

  These sheets use explicit classes and cell dimensions. The terminal
  omits descendant selectors, radii, transitions and subpixel spacing.

  The multi-diff changed-files list's
  `media/multiDiffEditorWithFileList.css` is projected by the converted DOM
  row builder: clipped file/folder labels, one-cell spacing, twisties and the
  trailing Git status color. It has no DOM row class IDs (the geometry and
  theme colors are inline `Style`s); font and selector rules are browser-only,
  and its geometry uses the shared SplitView.

- The editor registers every sheet once in `View.init` through
  `editorCss.register(document)` and `editorContribCss.register(document)`.
  The workbench registers its own sheets in
  `src/vs/workbench/browser/workbenchCss.zig` from `renderWorkbench`.
  `Document.clear()` preserves them.
- Theme variables (`var(--vscode-...)`) are an editor-boundary problem. A themed
  port exposes a `Colors` input and builds its `styles` outside the static table;
  the TUI resolves theme IDs and re-registers the sheet range. The first ports
  are theme-free.
- Unsupported browser-only rules are omitted with a header comment:
  `box-sizing`, `box-shadow`, `border-radius`, transitions,
  animations, media queries, `!important`, descendant selectors and span rules.
  A widget chooses the class records it needs; there is no selector engine.
- Keep inline geometry (position/size) where the terminal view already computes
  it; classes can still contribute the CSS declaration and are overridden by the
  inline style.

The ports attach classes in the terminal view:

- `View.block_root` and each block node (`blockDecorations_css`),
- the line-scroll content and each `ViewLine` DOM node (`viewLines_css`),
- `View.overlay_widgets_root` (`overlayWidgets_css`),
- the editor group's retained watermark and action rows (`editorgroupview_css`),
- the find widget's resize handle (`sash_css`),
- each gutter fold cell (`folding_css`); the margin root carries its
  `HoverStyle`, which reveals the hidden expanded icons while the gutter is
  hovered;
- the Search sidebar form attaches the `searchview_css` classes. Its windowed
  result rows use the stylesheet's spacing and match/replacement paint rules.
  Rounded input outlines use negotiated cell borders and fall back to a themed
  background. Browser textarea mirrors, font metrics, and high-contrast
  dashed borders have no direct terminal equivalent.

The sidebar, editor splits, diff gutter and terminal splitters use the sash
cursor declarations with their cell hit tests. Hover changes only the resize
cursor. The terminal omits VS Code's `.monaco-sash.hover:before` highlight
and uses `sash.hoverBorder` for active drags on workbench dividers and the
find widget's resize handle.
The terminal uses one-cell sash geometry. Limit and disabled state are
explicit `SashState` classes with state-aware cursors and drag gating; linked
orthogonal handles, hover delay and class leases remain outside the port.

## Examples

`ui/examples/css.zig` (`zig build example-css`, also in the gallery) shows a
local class enum and sheet, ordered merging, inherited text color/attributes, an
explicit `false`, and an inline text declaration that beats an inherited class
value.

## Native backend note

`ui.css.Sheet` and class enums are plain data. A future native renderer can
define the same enum names and values with a different `styles` array (pixel
units or a different scale) at comptime; the cascade and document table do not
depend on terminal cells. No backend parameter or px unit is added yet.

## Limitations

- No selectors/specificity, `!important`, custom properties, media queries,
  animations, transitions, pseudo-elements or unit conversion. Codicon
  `~spin` is not a CSS animation: terminal label renderers replace it with the
  built-in `<spinner>` element (the circle glyph variant), and callers can
  choose its braille variant or toggle `Node.setAnimate`.
- `visibility` cascades and affects focusability; the cell painter still does
  not hide boxes with `visibility: hidden` (pre-existing behavior).
- `display: contents` has no hover target.
- Style arrays are owned by the document; class ID ranges are a manual registry.
- Hover remains a paint-only `Element.hover_style` overlay; there is no
  `:hover` selector pipeline. `HoverStyle.visibility` can reveal paint-hidden
  descendants while an ancestor is hovered (the folding gutter uses this for
  `.margin-view-overlays:hover .codicon`), but the library applies the
  declaration to the whole hovered subtree; it does not match selectors.
- `visibility: hidden` now skips the element's background, border and text in
  the painter; layout and hit testing are unchanged, and a descendant with
  `visibility: visible` still paints.


## Merge editor stylesheet

The upstream merge editor stylesheet
(`vscode/src/vs/workbench/contrib/mergeEditor/browser/view/media/mergeEditor.css`)
is not ported: the terminal launch resolves conflicts against the result editor
and has no three-pane merge view, gutter or conflict-action widgets yet. No
class-ID range is allocated in this document. A future merge view port must
assign a disjoint `u16` range, add a `view/media/mergeEditor_css.zig` sheet, and
record the omitted selectors here.

Layout geometry is owned by the derived box tree, not style declarations or DOM
node payloads. Measure a laid-out node through `Node.boundingRect()` after
`Window.ensureLayout()`, or query a caller-owned layout tree directly.
Authored cell lengths, percentages, edge/gap declarations, translations and
flex factors use compact `f32` fields. The cascade converts padding, borders,
margins, gaps and translations to signed Q25.6 `LayoutUnit`; cell/percentage
dimensions resolve at layout time. Keep existing literal syntax and use
`@floatCast` at dynamic `f64` host authoring boundaries. Box geometry and inline
layout operate in fixed-point units; only dimensionless scaling ratios use
floating-point arithmetic. Paint snaps edges to cells. The CSS subset still
has no parser or general `calc()` expression support.
