# UI DOM Geometry Readback and Fixed-Point LayoutUnit Plan

**Status:** implemented; standalone UI tests and integration compile checks passed. See §7 for measured sizes, benchmark results and full-suite status.

## 1. Context & Problem

Following commit `9ded1dc3` (`perf(ui)!: pool and compact DOM nodes`), the `ui` DOM node types have the following footprint:

- `Node` header: **56 B** (`parent`, `first_child`, `next`, `prev`, `document`, `rare`, `ownership`, `kind`).
- `ElementNode`: **120 B** (`Node` + `Element`).
- `TextNode`: **160 B** (`Node` + `Text`).

Despite separating cold attributes/listeners into `NodeRareData`, pooling `Style` out-of-line, and compacting the `Node` header, two major sources of memory bloat and per-pass work remain:

1. **DOM nodes carry layout geometry readback (`rect: Rect`):**
   Both `dom.Element` and `dom.Text` (`ui/src/dom/dom.zig`) embed `rect: Rect = .{}` (`4 × f64 = 32 B`), consuming **26.7%** of `ElementNode` (32 B of 120 B) and **20.0%** of `TextNode` (32 B of 160 B).
   On every solve, `layoutTree` and `layoutSubtree` (`ui/src/layout/layout.zig`) perform a full-subtree `copyRects` walk copying `LayoutBox.rect` back into DOM nodes, and `BoxTree.shiftBox` (`ui/src/layout/box.zig`) mirrors translations into `Element.rect` / `Text.rect` alongside layout boxes. Yet:
   - Paint (`ui/src/render/paint.zig`) reads `LayoutBox` exclusively.
   - Hit testing (`BoxTree.hitTestBox` in `ui/src/layout/box.zig`) reads `LayoutBox` exclusively.
   - In production widgets, only `ui/src/widgets/select.zig` (`openPopup`, `popupOptionAt`) and `ui/src/widgets/inputbox.zig` (`handleMouse`) read `.rect` from a DOM node (aside from tests in `ui/tests/layout.zig` and `ui/tests/surface.zig`).

2. **All layout geometry and style lengths use 64-bit floats (`f64`):**
   `Rect`, `Edges`, `Margin`, `MarginEdge`, `Gap`, `Dimension`, `Style`, `ComputedStyle`, `LayoutBox`, `TextFragment`, `InlineFragment`, and `LineEllipsis` store coordinates and lengths in `f64` (8 B per scalar).
   - Each `LayoutBox` stores `rect`, `padding_rect`, `content_rect`, and `cell_border` (`4 × 32 B = 128 B` for geometry alone) plus `ComputedStyle` (`~380+ B` with padding).
   - `ui/src/layout/text_layout.zig` already had to introduce an explicit `Prefix` union (`integral: []u32` vs `fractional: []f64`) solely to halve prefix-sum memory on integral text runs because `f64` arrays were twice as large as needed.

---

## 2. WebKit Reference Architecture

WebKit solves both problems with two complementary mechanisms that align directly with `docs/terminal-ui.md` §5.3:

### 2.1 DOM Nodes Carry Zero Layout Geometry

In WebKit (`Source/WebCore/dom/Node.h`, `Element.h`), `Node`, `Element`, and `Text` store no bounding rectangle or coordinates. Layout geometry lives exclusively on the render/layout tree (`RenderObject` / `Layout::BoxGeometry`). When script or chrome asks for geometry (e.g., `Element::getBoundingClientRect()`), WebCore queries the element's attached renderer/box on demand, triggering layout if dirty and returning a zero rect when detached or `display: none`.

`docs/terminal-ui.md` §5.3 already records this boundary as the reason `BoxTree` exists: geometry belongs to the layout tree rather than polluting the DOM. Removing `rect` from `Element` and `Text` completes that split.

### 2.2 Fixed-Point 32-Bit `LayoutUnit` (Q25.6 `int32_t`) for CSS Layout and `calc()`

In WebKit (`Source/WebCore/platform/LayoutUnit.h`), layout boxes, resolved lengths (`calc()`, percentages, flexbox distribution, centering offsets), and text run metrics are **not** stored as `double` (`f64`) and **not** stored as plain truncated whole `int`s. WebKit uses **`LayoutUnit`**, a signed 32-bit fixed-point number (`int32_t`) with `kFractionalBits = 6` (Q25.6, i.e., units of `1/64` of a logical unit). Arithmetic saturates at bounds, and multiplication/division promotes to `int64_t` intermediates to avoid overflow.

#### Why Plain Whole-Cell `i32` Is Insufficient Inside the Solver

Although the terminal displays whole cells (`CellGrid`), replacing `f64` with unscaled whole integers (`i32`) inside the layout solver breaks several real CSS and UI behaviors exercised in `ui/tests/layout.zig` and `ui/src/surface.zig`:

- **Exact half-cell coordinates:** `50%` of height `5` resolves to `2.5`, `text-align: center` on odd slack (`"a bb"` / `"abc"`) produces `0.5` and `3.5`, and `Surface.elementFromPoint` / `pointerAt` / `updateHoverAt` probe cell centers at `col + 0.5`, `row + 0.5`.
- **Fractional flexbox / justify / percentage distribution and future `calc()`:** `ui/tests/layout.zig` exercises `taffy flex: basis shrink, row` (`200.0 / 3.0` and `100.0 / 3.0`), `justify-content: space-around` (`35.0 / 3.0`, `45`, `235.0 / 3.0`), `space-evenly`, `align-content: stretch`, and fractional `flex_grow` (`0.2`, `0.4`). Future CSS `calc()` expressions (e.g. `calc(50% - 1)` on odd widths) require the same fractional accumulator precision.
- **Preventing cumulative gaps on edge-snapping:** Truncating each item's width mid-layout turns three `33.33`-cell items in a `100`-cell container into `33 + 33 + 33 = 99 != 100` (or `2 + 2 = 4 != 5`), leaving visible 1-cell gaps. Accumulating exact Q25.6 positions across siblings (`x = 0`, `33.33`, `66.67`, `100.0`) and snapping edges at paint time (`left = snap(x)`, `right = snap(x + w)` — which `CellGrid.fillRect` and `ClipBounds` in `ui/src/render/cell.zig` and `ui/src/render/paint.zig` already do, mirroring WebKit's `pixelSnappedIntRect`) produces contiguous `[0, 33]`, `[33, 67]`, `[67, 100]` cell intervals.

#### Bit-Split Trade-Off Comparison

| Representation | Size | Scale (`1 cell =`) | Max Cell Magnitude | Half/Quarter Exact? | Max Rounding Error | Notes |
| --- | --- | --- | --- | --- | --- | --- |
| `f64` (current) | 8 B | IEEE-754 | `~9e15` | Yes | ~0 | 2x memory footprint; float rounding drift across deep trees |
| Plain `i32` | 4 B | `1` | `±2,147,483,647` | No (truncates `.5`) | `0.5` cells | Breaks centering, `50%` odd heights, cell centers (`+ 0.5`), Taffy ratios |
| **`LayoutUnit` Q25.6 (WebKit)** | **4 B** | **`64`** | **`±33,554,431`** | **Yes (`32`, `16`, ...)** | **`0.0078125` (`1/128`)** | **Matches WebKit; ±33.5M cells easily covers multi-million-line virtual scroll containers** |
| Fixed-point Q23.8 | 4 B | `256` | `±8,388,607` | Yes | `0.00195` (`1/512`) | 4x smaller range; unnecessary sub-cell precision for terminal grids |
| Fixed-point Q21.10 | 4 B | `1024` | `±2,097,151` | Yes | `0.00049` (`1/2048`) | Tight range limit near ~2M rows in giant files |

**Decision:** Use **Q25.6 signed 32-bit `LayoutUnit`** (`i32`, `raw = cells * 64`). ±33.5 million cells safely accommodates large editor buffers and virtual scroll containers while cutting geometry size by 50% and making integer snapping a cheap shift/round operation.

---

## 3. Target Memory Budget

Estimates assume standard 64-bit alignment/padding (`@alignOf(usize) == 8`):

| Type | Current Size | Target Size | Delta | Phase | Notes |
| --- | --- | --- | --- | --- | --- |
| `dom.Node` | 56 B | 56 B | 0 B | — | Already compact |
| `dom.ElementNode` | 120 B | **88 B** | **-32 B (-26.7%)** | Phase 1 | Drops `Element.rect: Rect` |
| `dom.TextNode` | 160 B | **128 B** | **-32 B (-20.0%)** | Phase 1 | Drops `Text.rect: Rect` |
| `style.Rect` | 32 B (`4 × f64`) | **16 B** (`4 × LayoutUnit`) | **-16 B (-50.0%)** | Phase 2 | Halves all 3 rects on every `LayoutBox` |
| `box.TextFragment` | 40 B | **32 B** | **-8 B (-20.0%)** | Phase 2 | `[]const u8` (16 B) + `3 × LayoutUnit` (12 B) + 4 B pad |
| `box.InlineFragment` | 32 B | **16 B** | **-16 B (-50.0%)** | Phase 2 | `4 × LayoutUnit` |
| `box.LineEllipsis` | 40 B | **20 B** | **-20 B (-50.0%)** | Phase 2 | `4 × LayoutUnit` + `bool` (+ align pad) |
| `style.Dimension` | 16 B | **8 B** | **-8 B (-50.0%)** | Phase 3 | Union payload `f32` / `LayoutUnit` (both 4 B) + tag |
| `style.Edges` | 32 B (`4 × f64`) | **16 B** (`4 × LayoutUnit`) | **-16 B (-50.0%)** | Phase 3 | Computed border/padding edges |
| `style.MarginEdge` / `Margin` | 16 B / 64 B | **8 B / 32 B** | **-50.0%** | Phase 3 | Computed margin edges |
| `style.Gap` | 16 B | **8 B** | **-8 B (-50.0%)** | Phase 3 | `2 × LayoutUnit` |
| `style.Style` | ~600 B | **~320 B** | **~-45%** | Phase 3 | Shrinks `Document.style_pool` & `StyleTable` |
| `style.ComputedStyle` | ~380 B | **~220 B** | **~-40%** | Phase 3 | Embedded directly inside every `LayoutBox` |
| `box.LayoutBox` | ~650 B | **~400 B** | **~-38%** | Phases 2+3 | Combined `Rect`, `Edges`, `max_content_width`, `ComputedStyle` savings |

---

## 4. Phased Implementation Plan

### Phase 1: Remove `rect` from DOM Nodes (`Element` & `Text`) — WebKit DOM/Layout Split

**Goal:** Eliminate the 32 B `rect` field from `ElementNode` and `TextNode`, remove `copyRects` / DOM rect writeback from `layoutTree` / `layoutSubtree` / `shiftBox`, and expose on-demand bounding-rect queries through `Document` without coupling `dom.zig` to `box.zig`.

1. **Remove `rect` fields in `ui/src/dom/dom.zig`:**
   - Delete `rect: Rect = .{}` from both `Text` (`ui/src/dom/dom.zig`) and `Element` (`ui/src/dom/dom.zig`).
2. **Add `GeometryProvider` hook on `dom.Document`:**
   - Mirror `MutationObserver` on `Document` so `dom.zig` stays decoupled from `box.zig`:
     ```zig
     pub const GeometryProvider = struct {
         context: *anyopaque,
         bounding_rect: *const fn (context: *anyopaque, node: *const Node) Rect,
     };
     ```
   - Store `geometry_provider: ?GeometryProvider = null` on `Document`, with `Document.setGeometryProvider(self: *Document, provider: ?GeometryProvider) void`.
   - Expose `Node.boundingRect(self: *const Node) Rect` returning `provider.bounding_rect(provider.context, self)` or `.{}` if no provider is attached or the node has no layout box (`display: none`, detached).
   - Keep `boundingRect()` pure/non-mutating (or let callers like `Surface` ensure layout is fresh before reading); document whether layout must already be current or add an optional layout-sync hook if `Surface` callers expect auto-layout like WebKit's `getBoundingClientRect()`.
3. **Wire `BoxTree` and `Surface`:**
   - Add `BoxTree.geometryProvider(self: *const BoxTree) dom.GeometryProvider` (`ui/src/layout/box.zig`) implemented via `self.node_boxes.get(@constCast(node))` → `box.rect`, returning `.{}` when absent.
   - Register `doc.setGeometryProvider(box_tree.geometryProvider())` in `Surface.init` and clear `self.doc.setGeometryProvider(null)` in `Surface.deinit` (`ui/src/surface.zig`), alongside `setObserver`.
4. **Remove DOM writeback in layout & box translation:**
   - Delete `copyRects` calls in `layoutTree` and `layoutSubtree` (`ui/src/layout/layout.zig`), retaining a tiny `clearNeedsLayoutSubtree` walk (or tracking `needs_layout` clearing without DOM pointer dereferences).
   - Remove the `if (box.owner) |owner| ...` DOM rect writeback inside `BoxTree.shiftBox` (`ui/src/layout/box.zig`), unifying `shiftBox` and `shiftBoxLayoutOnly`.
5. **Migrate callers and tests:**
   - Update production DOM rect readers:
     - `ui/src/widgets/select.zig`: replace `element.asElement().rect` (`openPopup`) and `popup.asElement().rect` (`popupOptionAt`) with `element.boundingRect()` / `popup.boundingRect()`.
     - `ui/src/widgets/inputbox.zig`: replace `root.asElement().rect.x` (`handleMouse`) with `root.boundingRect().x`.
     - Audit `src/` for any remaining `.asElement().rect` or `.asText().rect` accesses.
   - Update `layout.layoutDocument(&doc)` (either return a `BoxTree` wrapper or migrate callers in `ui/tests/layout.zig` and `ui/tests/surface.zig` to read `tree.find(node).?.rect` or `node.boundingRect()` with a persistent `BoxTree`).
   - Tighten size assertions in `ui/tests/dom.zig` (`test "Node: compact struct sizes stay bounded"`):
     - `@sizeOf(Node) <= 64` (remains 56 B)
     - `@sizeOf(ElementNode) <= 96` (target 88 B)
     - `@sizeOf(TextNode) <= 136` (target 128 B)

---

### Phase 2: Fixed-Point `LayoutUnit` (Q25.6 `i32`) for Geometry, Layout Solver, and Paint

**Goal:** Replace `f64` with signed 32-bit fixed-point `LayoutUnit` across geometry structs, `LayoutBox` caches/fragments, the layout solver, text layout, and the cell painter.

1. **Create `ui/src/style/layout_unit.zig`:**
   - Define `pub const LayoutUnit = packed struct(i32) { raw: i32 = 0 }` (or `extern struct`) with `pub const fractional_bits = 6;`, `pub const scale = 1 << fractional_bits;` (`64`).
   - Constructors & constants:
     - `zero`, `one`, `half`, `max_val`, `min_val`
     - `fromInt(v: i32)`, `fromUsize(v: usize)` (saturating)
     - `fromFloat(v: anytype)` (`@round(v * scale)` clamped to `[minInt(i32), maxInt(i32)]`)
     - `toFloat(self: LayoutUnit) f64`
   - Saturating fixed-point arithmetic:
     - `add`, `sub`, `neg`, `abs`, `min`, `max`, `clamp`
     - `mul(a, b)` and `div(a, b)` using `i64` intermediates (`@divTrunc`, rounding half/truncate matching CSS/WebKit invariants)
     - `mulFloat(unit, ratio: f64)` / `scaleByRatio(unit, num: f64, den: f64)` for flex grow/shrink factors and image aspect ratios without accumulating float drift in stored positions.
   - Whole-cell conversions:
     - `floor(self) i32`, `ceil(self) i32`, `round(self) i32` (`(self.raw + 32) >> 6` / edge-aware rounding matching current `cell.snap`)
     - `snap(self) usize` (non-negative clamped integer conversion replacing `cell.snap(f64)`).
   - Export `LayoutUnit` from `ui/src/style/style.zig` and `ui/src/ui.zig`.

2. **Convert geometry and box-tree payloads:**
   - `style.Rect`: `x, y, w, h: LayoutUnit` (`32 B → 16 B`), updating `right()`, `bottom()`, `isEmpty()`, `inset()`, `intersect()`.
   - `box.TextFragment`: `x, y, width: LayoutUnit` (`40 B → 32 B`).
   - `box.InlineFragment`: `x, y, w, h: LayoutUnit` (`32 B → 16 B`).
   - `box.LineEllipsis`: `x, y, height, text_y: LayoutUnit` (`40 B → 20 B`).
   - `box.LayoutBox.max_content_width`: `?LayoutUnit` or sentinel `LayoutUnit{ .raw = -1 }` (`max_content_width` is always non-negative when computed).
   - `BoxTree.elementFromPoint(x: LayoutUnit, y: LayoutUnit)` / `pointerAt` / `translateSubtree(dx: LayoutUnit, dy: LayoutUnit)` (`Surface.elementFromPoint` / `pointerAt` / `updateHoverAt` pass `col + 0.5` as exact `LayoutUnit{ .raw = @intCast(col * 64 + 32) }`).

3. **Convert `ui/src/layout/layout.zig` and `ui/src/layout/text_layout.zig`:**
   - Convert `Constraints`, `Forced`, `Size`, `ResolvedMargins`, `FlexItem`, `FlexLine`, and `AtomicLeaf` / `EdgeLeaf` / `Segment` / `Line` / `Wrapped` coordinates from `f64` to `LayoutUnit`.
   - Collapse `text_layout.Prefix` (`union(enum) { none, integral: []u32, fractional: []f64 }`) into a single uniform `[]LayoutUnit` (4 B per entry even for lines containing fractional atomic items — eliminating the union dispatch and float conversion).
   - Keep **only** dimensionless scaling ratios in `f64`/`f32`:
     - `flex_grow` / `flex_shrink` distribution inside `resolveFlexibleLengths` computes fractional remaining shares from `LayoutUnit` free space using `f64` weights and writes rounded `LayoutUnit` `target_main`.
     - Replaced-image aspect-ratio scaling (`scaledCells`) computes `ratio` in `f64` and returns whole/Q25.6 `LayoutUnit`.

4. **Convert `ui/src/render/cell.zig` and `ui/src/render/paint.zig`:**
   - Replace `cell.snap(value: f64)` on `Rect` and `fillRect` paths with `LayoutUnit.snap()` (shift/round in integer registers, zero `f64` conversions on the paint hot path; `RoundedCellFrame`, `ClipBounds`, `drawBorder`, `drawCellBorder`, `paintImage`, `clearBordersRect`, `tintRect`).

5. **Update fractional layout test tolerances (`ui/tests/layout.zig`):**
   - For repeating-third Taffy assertions (`200.0 / 3.0`, `35.0 / 3.0`, `235.0 / 3.0`), Q25.6 precision is `1 / 64 = 0.015625` cells vs the current `expectClose(..., 0.001)`. Update `expectClose` tolerance for converted `LayoutUnit.toFloat()` values to `1.0 / 64.0` (`0.016`) and verify snapped painted cell edges match Taffy's exact whole-cell edges (`67` + `33`, `12` / `45` / `78`, zero gaps).

---

### Phase 3: Compact `Style` & `ComputedStyle` (`f32` Authoring + `LayoutUnit` Computed)

**Goal:** Shrink `Style` (~600 B → ~320 B) and `ComputedStyle` (~380 B → ~220 B, reducing `LayoutBox` from ~650 B to ~400 B) while preserving ergonomic authoring for existing `*_css.zig` sheets and widget styles.

1. **Authoring Representation Options (`Style`, `EdgeDecl`, `MarginDecl`, `GapDecl`):**
   - **Option 3a (Recommended — `f32` authored, `LayoutUnit` computed):**
     - Store `f32` in `EdgeDecl`, `MarginDecl`, `GapDecl`, `Gap` inputs, `translate_x` / `translate_y`, `flex_grow` / `flex_shrink`, and `.cells: f32` / `.percent: f32` in `Dimension` / `MarginEdge`.
     - Convert `.cells` to `LayoutUnit` (`LayoutUnit.fromFloat`) inside `Style.applyTo` / `Style.applyToMasked` when populating `ComputedStyle` (`ComputedStyle.padding`, `border`, `margin`, `gap`, `translate_x`, `translate_y` use `LayoutUnit`; resolved `.cells` in `Dimension` can also convert at `applyTo` time or `resolveDimension` time).
     - **Why:** Existing struct literals across all `src/*/*_css.zig`, `ui/tests/`, and `src/tui/` (e.g., `.{ .width = .{ .cells = 10 }, .padding = .{ .left = 1 } }`) continue to typecheck unchanged without wrapping every literal in `.fromInt(...)`, while halving `Dimension` (16 B → 8 B), `Edges` (32 B → 16 B), `Margin` (64 B → 32 B), `Gap` (16 B → 8 B), and `Style` (`~600 B → ~320 B`).
   - **Option 3b (Strict `LayoutUnit` everywhere in `Style`):**
     - Requires updating every `.cells = ...`, `EdgeDecl`, `MarginDecl`, `GapDecl`, and `translate_*` literal across `ui/` and `src/` to construct `LayoutUnit` explicitly. Higher churn with no extra memory savings over Option 3a because `f32` and `LayoutUnit` are both 4 B.

2. **Future CSS `calc()` Extension Point:**
   - With `f32` percentages and 32-bit `LayoutUnit` cell offsets, a linear `calc()` expression (`a% + b cells`, covering WebKit's common `CalculationValue` / `Length::Calculated` fast form) fits into an 8–12 B tagged struct (`percent: f32, cells: LayoutUnit`) without reintroducing `f64` into `Style` or `ComputedStyle`.

---

## 5. Follow-Up Opportunities (Out of Scope for Phases 1–3)

- **Compact `TextNode` paint fields:** `dom.Text` (`128 B` after Phase 1) will still hold `paint: PaintStyle` (`~18 B`) + `paint_ref: ?*const PaintStyle` (`8 B`) + `flow` + `inline_buf: [24]u8`. Deduplicating default `paint` or sharing `paint_ref` / inline representation could push `TextNode` toward `96–104 B`.
- **`BoxTree.node_boxes` lookup:** Profile `Node.boundingRect()` and `BoxTree.rebuildSubtree` before considering any box pointer on `Node` — do **not** add 8 B back to the 56 B `Node` header without profiling justification.

---

## 6. Verification & Benchmarking Plan

Run the full test and boundary suite after each phase (per `AGENTS.md`, `ui-bench` and `ui` unit tests run with `-Dmagickwand=false` unless submodules are built, and root `zig build test` on macOS requires `BypassSandbox: true` for system framework resolution):

1. **Structural & Test Suites (after every phase):**
   ```sh
   zig build --build-file ui/build.zig test -Dmagickwand=false
   zig build --build-file ui/build.zig check -Dmagickwand=false
   zig build check-workbench
   zig build ui-test -Dmagickwand=false
   zig build test -Dmagickwand=false
   ```
2. **Phase-Specific Unit Tests:**
   - **Phase 1:** Tightened `@sizeOf(ElementNode) <= 96` and `@sizeOf(TextNode) <= 136` in `ui/tests/dom.zig`; `node.boundingRect()` tests for attached, detached, `display: none`, and cleared/replaced `BoxTree` states.
   - **Phase 2:** `LayoutUnit` unit tests in `ui/tests/` covering `fromFloat`/`toFloat`, half-cell values (`0.5`, `-0.5`, `3.5`), edge rounding (`snap`), saturation on overflow/underflow, `mul`/`div` `i64` intermediate precision, and gapless multi-column layout + paint checks.
   - **Phase 3:** `@sizeOf(Style)`, `@sizeOf(ComputedStyle)`, and `@sizeOf(box.LayoutBox)` bound assertions plus cascade tests for `Style.applyToMasked` conversion to `LayoutUnit`.
3. **Benchmarks:**
   - Capture a same-machine baseline before Phase 1 and compare after each phase using:
     ```sh
     zig build --build-file ui/build.zig bench -Doptimize=ReleaseFast -Dmagickwand=false \
       '-Dbench-args=--runs 5 --allocated --only calibration,dom_ops,startup,scroll,flex,editor --write-baseline /tmp/ui-baseline.json'
     zig build --build-file ui/build.zig bench -Doptimize=ReleaseFast -Dmagickwand=false \
       '-Dbench-args=--runs 5 --allocated --only calibration,dom_ops,startup,scroll,flex,editor --baseline /tmp/ui-baseline.json --check'
     ```
   - Track RSS / peak allocated bytes and per-frame latency in `dom_ops`, `startup`, `scroll`, `flex`, and `editor` scenarios.
4. **Documentation Sync:**
   - Update `docs/terminal-ui.md` (§4.3 node sizes, §5 DOM/box geometry boundary, §2 whole-cell / Q25.6 unit note), `docs/css.md`, and `ui/README.md` as each phase lands.


## 7. Implementation results

All three phases use the derived box tree as the sole geometry owner.
`Node.boundingRect()` is a non-mutating read of the last completed solve;
call `Surface.ensureLayout()` before a fresh measurement. One-shot callers
own the `BoxTree` returned by `layoutDocument`. The solver, text layout,
intrinsic caches, retained translations and box paint/hit testing now hold
Q25.6 `LayoutUnit` values. Float arithmetic in the solver is restricted to
percentage, flex weight and image ratio calculations; flex distribution
rounds cumulative edges so repeated fractional shares do not leave gaps.

`style.Rect` / `ui.Rect` are the single fixed-point rectangle type across
layout, editor and workbench. `Rect.fromFloats` quantizes floating-point
inputs; `floatX()/floatY()/floatW()/floatH()` and edge accessors expose scalar
floating-point values where needed without a second rectangle type. Authored styles use option 3a (f32), including
cell-valued dimensions which resolve to `LayoutUnit` at layout time. The
computed margin edge retains its auto tag separately from its resolved cell
length. `calc()` is still a future extension, not an implemented parser.

Measured on the same 64-bit machine, against starting commit
`c96aa018c7bd388e6d3f2a11074db3909a3bf2a2` (the estimates in §3 were approximate):

| Type | Before (B) | After (B) | Reduction |
| --- | ---: | ---: | ---: |
| Node | 56 | 56 | 0% |
| ElementNode | 120 | 88 | 26.7% |
| TextNode | 168 | 136 | 19.0% |
| Rect | 32 | 16 | 50.0% |
| Style | 648 | 360 | 44.4% |
| ComputedStyle | 376 | 212 | 43.6% |
| LayoutBox | 712 | 480 | 32.6% |

The five-scenario ReleaseFast comparison (five runs of 20 steps, plus
calibration, with ImageMagick disabled) passed the harness's configured
regression limits. Requested allocation bytes per step, not allocator peak:

| Scenario | Before p50 | After p50 | Before bytes | After bytes |
| --- | ---: | ---: | ---: | ---: |
| startup | 299.0 µs | 315.9 µs | 585,588 | 493,750 |
| dom_ops | 7.45 ms | 6.23 ms | 22,890,464 | 12,400,160 |
| scroll | 31.0 µs | 27.9 µs | 0 | 0 |
| editor | 23.8 µs | 22.5 µs | 0 | 0 |
| flex | 257.4 µs | 316.4 µs | 0 | 0 |

Process peak RSS across the selected scenarios fell from 17,432,576 to
12,894,208 bytes (26.0%). Timing varies with machine load: a prior comparison
had a startup timing outlier, while the paired calibrated comparison passed.
The benchmark tracks requested allocation bytes, not peak live allocations.

The unit tests cover geometry-provider lifetimes, hidden/detached nodes,
fixed-point conversions/arithmetic, compact representation, masked cascade,
and gapless fractional flex painting with cell-center hit testing. Standalone
UI tests and semantic integration checks passed.

Final repository validation (single-Rect migration included):

- Standalone `ui` tests and check, root `check`, `check-tests` and
  `check-workbench`: passed. The fixed-point rectangle accessors and
  fractional grid split tests passed.
- Full root `zig build test -Dmagickwand=false -Dfast-dev` outside the
  sandbox: 10,183 tests passed, 142 skipped, 4 failed. Three failures (the
  coloured breadcrumbs glyph and two workbench chrome golden frames)
  reproduced with identical expected/actual differences on a clean archive
  of the starting commit. The FileSearchWorker cancellation test timed out
  waiting for its shell fixture's readiness file under full-suite load and
  passed when rerun in isolation. No baseline golden fixtures were changed.
- Rechecked the five benchmark scenarios against the same saved baseline
  after consolidating the rectangle API; the calibrated regression gate
  passed and requested allocation counts were unchanged from the table.
