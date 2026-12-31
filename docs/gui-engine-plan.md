# `ui` Library GUI Engine Plan (TUI + Native GUI)

Status: In Progress (Phases 0–4 + Select/ContextMenu/Gallery GUI implemented)

## 1. Goals & Scope

Extend the standalone `ui/` Zig library—currently a terminal-only DOM/CSS/layout/rendering engine—into a **dual-backend (TUI + native GUI) browser-like UI engine**.

### In Scope (Initial Milestone: `example-todo` + `example-markdown` on macOS GUI)
1. **Dual-backend `ui/` refactor**: Cleanly separate the portable engine core (DOM, styles/cascade, derived box tree, layout, events, image decoding, `WorkerIo` runtime) from presentation backends so both TUI (`CellGrid` + ANSI) and native GUI share one architecture with zero TUI regressions.
2. **Concrete vertical-slice targets first**: Drive the bringup directly by making **`ui/examples/todo.zig`** (interactive `InputBox`, flex layout, buttons, focus/Tab, mouse click/double-click, native caret & macOS IME) and **`ui/examples/markdown.zig`** (rich semantic HTML/GFM layout: headings, lists, tables, blockquotes, `<details>/<summary>`, `ScrollView`, `Checkbox`, `CopyButton`, inline SVG `<img>`, drag text selection, native cursors, and clipboard) work cleanly in a native macOS GUI window before expanding to the rest of the gallery or `minecode`.
3. **Single-window first**: One native top-level OS window hosting one `ui.Document`, `ui.BoxTree`, and presentation surface.
4. **macOS first (AppKit + Metal)**: Native desktop windowing via AppKit (`NSApplication`, `NSWindow`, `NSView`, `CAMetalLayer`) and hardware-accelerated 2D rendering via Metal, bridged to Zig through a thin Objective-C (`.m`) shim with a narrow C ABI header (matching `ui/native/`).
5. **macOS CoreText & native input**: CoreText (`CTFont`, `CTTypesetter`, `CTLine`) for proportional/monospace text shaping, layout, and glyph rasterization; native OS cursors (`NSCursor`); and full native text caret & IME composition support (`NSTextInputClient`).
6. **Browser-engine structure (pragmatic subset)**: Mirror WebKit/Blink pipeline stages (DOM -> Style -> Layout BoxTree -> Display List -> GPU/Cell Backend; OS Input/IME -> Event Dispatch -> Invalidation -> VSync Present) without attempting full HTML/CSS spec compliance (still no CSS/HTML parser or selector engine).
7. **Comptime cross-platform abstraction**: Define a comptime-checked platform backend contract in `ui/src/platform/` so Linux and Windows backends plug in later without modifying the engine core.

### Out of Scope (Deferred to Later Phases)
- Multi-window management, OS-native child popup windows, native OS menu bars, and drag-and-drop across OS windows.
- Full CSS spec features (CSS parser, selector engine, CSS Grid, 3D transforms, CSS filters, animations/transitions, arbitrary SVG path rendering in GPU).
- Multi-layer compositor trees / partial tile rasterization (single-surface display list submission first; structured so damage rects and composited scroll layers can be added later).
- Full `minecode` workbench GUI migration (covered only at the integration boundary; `ui/examples/` will serve as the primary GUI bringup targets first).

---

## 2. Current `ui/` Architecture Audit

`ui/` already follows a WebKit/TermDOM-inspired structure that maps remarkably well to a browser-style GUI engine:

### What Transfers Directly
- **DOM (`ui/src/dom/dom.zig`)**: Retained `ElementNode`/`TextNode` slab pools, circular-prev child links, `NodeRareData`, mutation notifications (`MutationObserver`), and `GeometryProvider` decoupling DOM from layout rects.
- **Styles & Sheets (`ui/src/style/style.zig`, `ui/src/style/css.zig`)**: `Style` declarations, `StoredStyle` + `StyleMask`, array-backed `StyleTable` (class IDs), inheritance rules (`ComputedStyle`), and paint-only `HoverStyle`.
- **Fixed-Point Coordinates (`ui/src/style/layout_unit.zig`)**: Q25.6 signed `LayoutUnit` (64 raw units = 1 logical unit) is already unit-agnostic—1.0 can represent 1 terminal cell in TUI or 1 CSS logical pixel (`px`/pt) in GUI.
- **Derived Box Tree & Layout (`ui/src/layout/box.zig`, `layout.zig`, `table.zig`, `list.zig`)**: Separate `LayoutBox` tree (`initial_containing_block`, `element`, `anonymous_inline`, `anonymous_flex_item`, `text`), WebKit-style `needs_rebuild`/`needs_layout` dirty bits, block/inline/flex/table formatting contexts, and `overflow` clip intersection.
- **Runtime & Async (`ui/src/runtime/`)**: Thread-affine `WorkerIo` fibers, `TimerWheel`, `WindowQueue`, `MessageChannel`, and HTTP image cache (`ui/src/net/http_cache.zig`).
- **Image Decoding (`ui/src/image/decode.zig`)**: Pinned PNG/JPEG/WebP/GIF/SVG decoding already produces pixel dimensions and RGBA/PNG payloads.

### Current Terminal Coupling to Refactor
| Subsystem | Current Files | Terminal Coupling |
| --- | --- | --- |
| **Window & Surface** | `ui/src/window.zig`, `ui/src/render/frame.zig` | `Window` hardcodes `Frame` (`CellGrid` double buffer), `ansi_buf`, `ColorDepth`, `cell_border.Capabilities`, `pointer.State` (OSC 22), `kitty.Runtime`, and `render(writer: *std.Io.Writer)`. |
| **Viewport & Units** | `ui/src/dom/dom.zig`, `ui/src/style/style.zig` | `Document` stores `cols`/`rows: usize` instead of logical viewport size + scale factor. `Dimension` only has `.auto`, `.cells`, `.percent`. `Color` lacks alpha (`a`). No typography or border-radius style fields. |
| **Text Measurement & Shaping** | `ui/src/dom/dom.zig`, `ui/src/layout/text_layout.zig`, `ui/src/text_width.zig` | Text layout assumes monospace cell widths via `doc.measure_width: fn(u21) u2`, fixed line height `1`, and byte-to-cell width arrays (`widths: []u8`). No font metrics, kerning, ligatures, shaping runs, or proportional caret hit-testing. |
| **Painting** | `ui/src/render/paint.zig`, `ui/src/render/decoration.zig` | `paintTree` traverses `BoxTree` and writes directly into `*CellGrid` (`putCodepoint`, `addBorderHorizontalSpan`, kitty placeholder cells). No backend-neutral paint IR / display list. |
| **Image Pipeline** | `ui/src/image/loader.zig`, `ui/src/dom/dom.zig` | `image_loader.Store` embeds `kitty.RuntimeListener`, `image_id`, `placement_id`, and cell placement geometry directly inside `Entry` and `Store`. |
| **Input, Cursor & IME** | `ui/src/dom/event.zig`, `ui/src/widgets/inputbox.zig`, `ui/src/terminal/screen.zig` | `MouseEvent` uses integer `x`/`y: usize` cells and line-only wheel deltas. `Modifiers` lacks `meta` (Cmd/Super). Only `key_down` exists (no `key_up`, no `repeat`). `TextCaret` uses integer `(column, row)` and imports `terminal/screen.zig` (`CursorShape`). No IME composition events or marked text range. |
| **Event Loop** | `ui/src/terminal/host_loop.zig`, `ui/src/terminal/wake.zig` | `HostLoop` polls `stdin` and POSIX pipes directly; GUI must integrate with the OS main run loop (`NSApplication` / `CFRunLoop`) and vsync cadence. |

---

## 3. Target Browser-Engine Architecture

The refactored `ui/` library mirrors a simplified WebKit/Blink frame pipeline where **DOM -> Style -> Layout -> Paint Traversal** is shared, and only **Text Shaping/Metrics**, **Render Target**, and **OS Host/Input** vary by backend.

```mermaid
flowchart TD
    subgraph Input["OS / Terminal Input"]
        TuiIn["TTY stdin bytes -> terminal/input.zig"]
        GuiIn["AppKit NSEvent + NSTextInputClient (IME)"]
    end

    subgraph Engine["Shared Browser-Like Core (ui/src/)"]
        DOM["DOM Tree (dom/)<br/>Nodes, Events, Focus, Selection, IME Composition"]
        Style["Style & Cascade (style/)<br/>StyleTable, ComputedStyle, Units, Fonts"]
        BoxTree["Derived Box Tree & Layout (layout/)<br/>Block, Flex, Inline, Table, Replaced"]
        TextEngine["Text Engine Interface (text/)<br/>Shaping, Line Metrics, Caret/Hit Queries"]
        PaintWalk["Paint Traversal (render/paint_tree.zig)<br/>Stacking, Clip Stack, Hover, Ellipsis, Selection"]
        Runtime["Runtime (runtime/)<br/>WorkerIo, WindowQueue, Timers, Image Decode"]
    end

    subgraph Backends["Presentation Backends (Comptime Selected)"]
        TuiBack["TUI Backend (backend/tui/)<br/>CellPainter -> CellGrid -> ANSI Diff -> TTY<br/>Kitty Images, OSC 22 Cursor"]
        GuiBack["GUI Backend (backend/gui/)<br/>DisplayList -> Metal Renderer -> CAMetalLayer<br/>CoreText Atlas, GPU Textures, NSCursor"]
    end

    TuiIn --> DOM
    GuiIn --> DOM
    DOM -->|MutationObserver| BoxTree
    DOM --> Style
    Style --> BoxTree
    TextEngine <--> BoxTree
    BoxTree --> PaintWalk
    Runtime --> DOM
    PaintWalk --> TuiBack
    PaintWalk --> GuiBack
```

### 3.1 Coordinate System & Units
- **`LayoutUnit` (Q25.6 `i32`)** stays the universal geometry unit across `BoxTree`, `layout.zig`, `text_layout.zig`, hit testing, and paint traversal:
  - **TUI mode**: `1.0 LayoutUnit` = 1 terminal cell (`scale_factor = 1.0`).
  - **GUI mode**: `1.0 LayoutUnit` = 1 CSS logical pixel (`px` / macOS `pt`). Device pixel snapping (`round(coord * scale_factor) / scale_factor`) happens only at the rasterization/Metal boundary, matching WebKit's `deviceScaleFactor`.
- **Viewport**: Replace raw `doc.cols` / `doc.rows` with `ViewportMetrics`:
  ```zig
  pub const ViewportMetrics = struct {
      width: LayoutUnit,           // logical px (GUI) or cells (TUI)
      height: LayoutUnit,
      scale_factor: f32 = 1.0,     // 2.0 on Retina, 1.0 on TUI
      cell_width: LayoutUnit = LayoutUnit.one,   // 1.0 in TUI; monospace advance in GUI
      cell_height: LayoutUnit = LayoutUnit.one,  // 1.0 in TUI; monospace line-height in GUI
      mode: BackendMode = .tui,
  };
  ```
  Keep `doc.cols` / `doc.rows` as compatibility helpers (or derived getters) during transition so existing TUI callers compile untouched.
- **Length Units (`Dimension` / `EdgeDecl` / `MarginDecl`)**:
  - Extend `Dimension` to:
    ```zig
    pub const Dimension = union(enum) {
        auto,
        cells: f32,
        px: f32,
        percent: f32,
    };
    ```
  - Resolution rule at cascade/layout time via `ViewportMetrics`:
    - In **TUI**: `.cells` -> `LayoutUnit.fromFloat(v)`; `.px` -> converts via nominal cell pixel size (e.g., `8×16`).
    - In **GUI**: `.px` -> `LayoutUnit.fromFloat(v)`; `.cells` -> converts via `cell_width` (horizontal) / `cell_height` (vertical).
  - **Payoff**: Existing cell-authored scenes (`ui/examples/*`) automatically render at readable sizes in the GUI window on day one, while GUI stylesheets can author exact `.px` metrics.

### 3.2 Style & Typography Extensions
Extend `ui/src/style/style.zig` while preserving compact bit-packing (`StoredStyle` / `CompactPaint`) so TUI memory/perf budgets do not regress:
- **`Color`**: Add `a: u8 = 255` (default opaque, source-compatible with all existing `.{ .r = ..., .g = ..., .b = ... }` literals). Update `PackedColor` or store alpha cleanly in `StoredStyle` (`r, g, b, a` with a separate presence bit).
- **Typography (inherited, ignored by TUI cell painter)**:
  - `font_family: ?FontFamilyId` (u16 index into `Document.font_families`, avoiding strings inside `StoredStyle`; ID `0` = default system UI font, ID `1` = default monospace font).
  - `font_size: ?f32` (logical px; default e.g. `13.0` / `14.0` in GUI, ignored in TUI).
  - `font_weight: ?FontWeight` (`u16` 100..900, `.normal = 400`, `.bold = 700`; existing `bold: ?bool` maps to `.bold`/`.normal`).
  - `font_style: ?FontStyle` (`.normal`, `.italic`; existing `italic: ?bool` interoperates seamlessly).
  - `line_height: ?LineHeight` (`.normal`, `.multiplier: f32`, `.px: f32`).
- **Box Visuals**:
  - `border_radius: ?CornerRadii` (`top_left`, `top_right`, `bottom_right`, `bottom_left` in logical px; `border_style = .rounded` supplies a sensible default radius in GUI when `border_radius` is unset).
  - `opacity: ?f32` (group/element alpha in GUI; ignored or mapped to dim in TUI).
- **Caret & Selection**:
  - Move `CursorShape` (`.block`, `.bar`, `.underline`) out of `terminal/screen.zig` into `style/style.zig` (or `dom/dom.zig`) and re-export from `screen.zig` for compatibility.

### 3.3 Text Engine Abstraction (Unifying TUI Cell Layout and CoreText)
Inline layout (`ui/src/layout/text_layout.zig`) is the single biggest divergence between TUI and GUI. Following WebKit's `FontCascade` / `InlineTextBox` split:

1. **Introduce `ui/src/text/engine.zig`**:
   A backend-provided text shaping and measurement interface (passed into `LayoutContext` from the owning `Window`/backend):
   - **`FontDesc`**: `{ family: FontFamilyId, size_px: f32, weight: FontWeight, italic: bool }`.
   - **`LineMetrics`**: `{ ascent: LayoutUnit, descent: LayoutUnit, leading: LayoutUnit, line_height: LayoutUnit }`.
   - **`ShapedRun`**: Backend-owned handle (or arena-allocated slice of `PositionedGlyph` + `LineMetrics` + `width: LayoutUnit` + UTF-8 byte range).
     - On **TUI**: `ShapedRun` is lightweight (no glyph array—just borrows processed UTF-8 text + cell width, keeping current TUI zero-allocation fast path intact!).
     - On **GUI (macOS)**: `ShapedRun` stores a shaped glyph sequence (`glyph_id: u16`, `font_id: u32`, `x_offset: f32`, `y_offset: f32`, `x_advance: f32`, `utf8_offset: u32`, `is_color: bool`) produced by CoreText (`CTLine` / `CTRun`) in the layout scratch arena—or retains an arena-pooled `CTLineRef` handle released on scratch reset.
   - **Core operations**:
     - `fontMetrics(font: FontDesc) LineMetrics`
     - `measureSpan(font: FontDesc, utf8: []const u8) LayoutUnit`
     - `breakLine(font: FontDesc, utf8: []const u8, max_width: LayoutUnit, allow_break_word: bool) LineBreakResult` (in TUI: existing UAX #14 + cell width; in GUI: `CTTypesetterSuggestLineBreak` / `CTTypesetterSuggestClusterBreak` or UAX #14 + CoreText run measurement for mixed inline elements & atomic inline boxes!)
     - `shapeFragment(allocator, font: FontDesc, utf8: []const u8) !ShapedRun`
     - `caretOffsetForByte(run: ShapedRun, byte_index: usize) LayoutUnit` (for painting the caret & `firstRectForCharacterRange:`)
     - `byteIndexForX(run: ShapedRun, local_x: LayoutUnit) usize` (for click/drag caret placement & `characterIndexForPoint:`)
2. **`TextFragment` update (`ui/src/layout/box.zig`)**:
   - Add `height: LayoutUnit`, `baseline: LayoutUnit`, and optional `shaped_run_index: u32` (index into `BoxTree`'s scratch shaped-run array; `none` on TUI).
   - Keep `text`, `x`, `y`, `width` intact so selection, ellipsis, and `inlineClientRects` work identically in both modes.
3. **Mixed Inline Runs (Spans + Atomic Inline Boxes)**:
   - `text_layout.zig` continues to own whitespace collapsing (`white-space`), mixed inline element borders/padding (`EdgeLeaf`), atomic inline boxes (`<img>`, `<spinner>`, `inline-block`), baseline alignment (`ascent`/`descent`), and `text-overflow: ellipsis`—delegating only width measurement, line-break fitting, and final fragment shaping to `TextEngine`.

### 3.4 Paint Traversal & Display List (`ui/src/render/`)
Currently `ui/src/render/paint.zig` mixes **tree traversal policy** (stacking order, z-index, `visibility`, hover overlay inheritance, `overflow` clip intersection, `text-overflow: ellipsis`, selection highlight ranges) with **CellGrid writes**.

Refactor painting into a **two-layer WebKit-like architecture**:

1. **Shared Paint Traversal (`ui/src/render/paint_tree.zig`)**:
   - Walks `BoxTree` in exact CSS paint order (background/border -> children -> out-of-flow/z-index), resolving inherited paint styles, hover chains, clip rects, selection highlights, ellipses, and focused caret.
   - Calls a **comptime `Painter` sink** (`comptime Sink: type`) so:
     - **TUI (`CellPainter`)** writes directly into `*CellGrid` with **zero intermediate display-list heap allocations**, keeping existing TUI frame benchmarks flat.
     - **GUI (`DisplayListRecorder`)** appends compact, cache-friendly draw commands into a frame-reused `DisplayList`.
2. **Backend-Neutral `DisplayList` (`ui/src/render/display_list.zig`)**:
   Flat arena/ArrayList command stream reset each frame:
   - `push_clip`: `{ rect: Rect, corner_radii: CornerRadii }`
   - `pop_clip`
   - `fill_rect`: `{ rect: Rect, color: Color, corner_radii: CornerRadii }`
   - `stroke_border`: `{ rect: Rect, widths: Edges, color: Color, style: BorderStyle, corner_radii: CornerRadii }`
   - `draw_text_run`: `{ origin_x: LayoutUnit, baseline_y: LayoutUnit, shaped_run: u32, color: Color, decorations: TextDecorations }`
   - `draw_text_decoration`: `{ x, y, width, thickness, color, style: UnderlineStyle }` (underline, curly squiggle, strikethrough, IME marked-text underline)
   - `draw_image`: `{ dest_rect: Rect, src_uv: Rect, image_key: ImageHandle, opacity: f32 }`
   - `draw_caret`: `{ rect: Rect, color: Color, shape: CursorShape }`
   - `draw_spinner`: `{ rect: Rect, frame: u8, variant: SpinnerVariant, color: Color }`
   - `push_opacity` / `pop_opacity` (for element opacity / modal dim backdrops)
   - **Bonus**: `DisplayList` is pure data—making GUI rendering **100% unit-testable headlessly** across Linux/macOS/Windows CI by asserting emitted commands, rects, clips, colors, and text runs!

### 3.5 Backend-Neutral Image Pipeline (`ui/src/image/`)
Decouple `ui/src/image/loader.zig` from `ui/src/terminal/image.zig` (kitty):
- `loader.Store` owns source resolution (`file://`, `data:`, `http(s)`), `WorkerIo` async fetching, HTTP cache (`ui/src/net/http_cache.zig`), decoding (`ui/src/image/decode.zig`), and GIF frame timing/streaming.
- Store decoded image data in a backend-neutral `DecodedImage` (`width_px`, `height_px`, `Payload` = PNG or RGBA8 pixels + optional animation stream).
- Replace direct `kitty.RuntimeListener` in `Store` with an opaque `ImageUploadSink` (or per-backend texture cache keyed by `Entry` ID + generation):
  - **TUI**: `terminal/image_sink.zig` adapts `Entry` -> kitty upload + placement + 297-cell clamping.
  - **GUI**: `backend/gui/texture_cache.zig` lazily decodes PNG->RGBA8 (if PNG pass-through was used, via CoreGraphics/libpng/MagickWand) and uploads to an `MTLTexture` (or `GpuTextureHandle`), updating in-place on GIF animation frames.
- `img` layout in `layout.zig` sizes `auto` dimensions from `width_px`/`height_px` in GUI (scaled by CSS pixels) and from `cell_width`/`cell_height` conversion in TUI.

### 3.6 Input, Pointer, Focus & IME Model (`ui/src/dom/event.zig`)
Upgrade the DOM event layer to match browser semantics while staying compatible with terminal events:
- **Modifiers**: Add `meta: bool = false` (Command on macOS, Super/Win on Linux/Windows) to `Modifiers` (fits in `u4`).
- **Keyboard Events**:
  - Support `key_up` alongside `key_down` (TUI emits only `key_down`; GUI emits both).
  - Add `repeat: bool` and `is_composing: bool` to `KeyEvent` (already present on `KeyboardEvent`).
  - Preserve real physical `code` (e.g. `KeyA`, `Digit1`) from OS keycodes rather than US-layout guessing when running under GUI.
- **Mouse / Pointer Events**:
  - Store logical float/fixed coordinates (`client_x: f32`, `client_y: f32`, or `LayoutUnit`) on `MouseEvent`, keeping integer `x`/`y` (`@intFromFloat` / `.floor()`) for TUI compatibility.
  - Support smooth wheel scrolling (`wheel_delta_x_px: f32`, `wheel_delta_y_px: f32`, `wheel_mode: enum { line, pixel }`) alongside discrete `wheel_x`/`wheel_y` lines.
  - Support native click counts (`NSEvent.clickCount` directly sets `MouseEvent.detail`).
- **IME & Text Input Events**:
  - Add `CompositionEvent`:
    ```zig
    pub const CompositionKind = enum { start, update, end };
    pub const CompositionEvent = struct {
        kind: CompositionKind,
        data: []const u8 = "",         // current preedit or committed UTF-8
        selected_start: usize = 0,     // byte offset within `data`
        selected_end: usize = 0,
        target: ?*dom.Node = null,
        ...
    };
    ```
  - Add `Listener` hooks: `key_up`, `composition_start`, `composition_update`, `composition_end`, `before_input`.
  - Add `TextInputState` on `Document` (published by the focused editable control such as `InputBox` or an editor surface):
    - Current text / marked (preedit) byte range / selected byte range
    - Caret rect in viewport logical coordinates (`caretRect() -> Rect`) so the OS IME knows where to anchor its candidate window (`firstRectForCharacterRange:`).
    - Callback/hook to query substring around caret or character index at a point.

---

## 4. Comptime Platform Abstraction (macOS First, Linux & Windows Ready)

To keep platform dependencies strictly isolated and zero-overhead, `ui/src/platform/` defines a **comptime-validated platform contract** selected via `builtin.os.tag` and build options (`-Dgui`).

### 4.1 Directory Layout

```text
ui/src/
├── ui.zig                        # Public API (exports TUI + GUI + shared core)
├── window.zig                    # Shared Window core (or generic over Backend)
├── dom/                          # Shared DOM, events, selection, IME state
├── style/                        # Shared Style, CSS StyleTable, LayoutUnit, FontDesc
├── layout/                       # Shared BoxTree, block/flex/table/inline layout
├── text/
│   ├── engine.zig                # Comptime-checked TextEngine contract
│   ├── cell_shaper.zig           # TUI monospace cell shaper (wraps text_width + linebreak)
│   └── glyph_atlas.zig           # Shared skyline/shelf rectangle packer for GUI glyph atlases
├── render/
│   ├── paint_tree.zig            # Shared BoxTree paint walker (comptime Sink)
│   ├── display_list.zig          # Backend-neutral DisplayList IR (for GUI & headless tests)
│   ├── cell.zig                  # TUI CellGrid (kept intact)
│   ├── cell_painter.zig          # TUI Painter sink (existing paint.zig logic)
│   ├── cell_border.zig
│   ├── decoration.zig
│   ├── frame.zig
│   └── grapheme.zig
├── image/
│   ├── decode.zig                # Shared image decoder
│   └── loader.zig                # Backend-neutral async image store
├── net/                          # Shared HTTP cache
├── runtime/                      # Shared WorkerIo, WindowQueue, TimerWheel, MessageChannel
├── terminal/                     # TUI host primitives (ansi, tty, input, kitty image, host_loop)
├── widgets/                      # Shared DOM widgets (InputBox, ScrollView, Select, Dialog, ...)
└── platform/
    ├── platform.zig              # Comptime backend selection + contract verification
    ├── types.zig                 # Shared platform value types (WindowConfig, OsEvent, GpuFrame, ...)
    ├── headless/
    │   └── backend.zig           # Deterministic mock GUI backend for cross-OS CI unit tests
    ├── macos/
    │   ├── backend.zig           # Zig wrapper implementing Platform contract
    │   ├── text.zig              # CoreText TextEngine + glyph rasterizer bridge
    │   ├── metal.zig             # Metal GpuBackend bridge (DisplayList -> draw batches)
    │   ├── macos_bridge.h        # Narrow C ABI header shared between Zig and Obj-C
    │   ├── app_window.m          # NSApplication, NSWindow, UiMetalView, NSTextInputClient, NSCursor
    │   ├── metal_renderer.m      # MTLDevice, CAMetalLayer, pipelines, vertex/atlas uploads
    │   ├── coretext_bridge.m     # CTFont, CTTypesetter, CTLine, CGBitmapContext glyph raster
    │   └── shaders.metal         # Metal shaders (SDF rects/borders, R8/BGRA8 glyphs, RGBA images)
    ├── linux/                    # (Future) Wayland/X11 + Vulkan/GL + HarfBuzz/FreeType + IBus
    └── windows/                  # (Future) Win32 + D3D11/12 + DirectWrite + TSF
```

### 4.2 Comptime Contract (`ui/src/platform/platform.zig`)

Each platform module exports four cohesive types validated at comptime via `validatePlatform(comptime P: type)`:

```zig
pub const NativeGuiPlatform = switch (builtin.os.tag) {
    .macos => if (build_options.gui) @import("macos/backend.zig") else @import("headless/backend.zig"),
    // Future:
    // .linux => if (build_options.gui) @import("linux/backend.zig") else @import("headless/backend.zig"),
    // .windows => if (build_options.gui) @import("windows/backend.zig") else @import("headless/backend.zig"),
    else => @import("headless/backend.zig"),
};
```

#### Contract Interfaces
1. **`P.App`** (Process & Run Loop):
   - `init(allocator, callbacks) !App`
   - `deinit(*App) void`
   - `run(*App) void` — enters native event loop (on macOS: `[NSApp run]`)
   - `stop(*App) void` — exits cleanly
   - `wake(*App) void` — thread-safe wake from `WorkerIo` / background threads (on macOS: `CFRunLoopSourceSignal` + `CFRunLoopWakeUp` or `dispatch_async_f(dispatch_get_main_queue(), ...)`)
   - `clipboardRead(*App, allocator) !?[]u8` / `clipboardWrite(*App, text: []const u8) !void`
2. **`P.Window`** (Single Native OS Window):
   - `create(*App, config: WindowConfig) !Window` (title, logical width/height, min size, resizable)
   - `destroy(*Window) void`
   - `setTitle(*Window, title: []const u8) void`
   - `metrics(*const Window) ViewportMetrics` (logical size + `scale_factor`)
   - `requestRedraw(*Window) void` (coalesced onto vsync / next frame)
   - `setCursor(*Window, pointer: style.Pointer) void`
   - `setImeEnabled(*Window, enabled: bool) void`
   - `setImeCursorRect(*Window, rect: style.Rect) void` (for candidate popup anchoring)
   - `cancelImeComposition(*Window) void` (called on blur / focus switch)
3. **`P.Renderer`** (GPU Presentation):
   - `init(allocator, window: *P.Window) !Renderer`
   - `deinit(*Renderer) void`
   - `resize(*Renderer, width_px: u32, height_px: u32, scale: f32) void`
   - `uploadAtlasRegion(*Renderer, atlas_kind: AtlasKind, x: u32, y: u32, w: u32, h: u32, pixels: []const u8) !void`
   - `uploadImage(*Renderer, id: u32, w: u32, h: u32, rgba: []const u8) !void`
   - `releaseImage(*Renderer, id: u32) void`
   - `submitFrame(*Renderer, display_list: *const DisplayList, clear_color: Color) !void`
4. **`P.Text`** (Platform Font & Text Shaping):
   - `init(allocator) !Text`
   - `deinit(*Text) void`
   - `resolveFont(*Text, desc: FontDesc) FontHandle`
   - `fontMetrics(*Text, font: FontHandle) LineMetrics`
   - `shapeLine(*Text, arena: Allocator, font: FontHandle, utf8: []const u8, max_width: ?LayoutUnit) !ShapedLine`
   - `rasterizeGlyph(*Text, allocator, font: FontHandle, glyph_id: u16, scale: f32) !RasterizedGlyph`
   - `hitTestX(*Text, run: ShapedRun, local_x: LayoutUnit) usize`
   - `caretOffset(*Text, run: ShapedRun, byte_index: usize) LayoutUnit`

### 4.3 `ui.Window` Dual-Backend Design
Preserve 100% compatibility for existing `ui.Window` TUI callers while exposing a unified GUI path:
- Extract the backend-neutral document/layout/hit-test/focus/hover/spinner/cursor core into `ui/src/window_core.zig` (or keep `Window` composed over a `Core` struct + backend state):
  - **`ui.Window`** (default TUI surface, existing API unchanged) wraps `WindowCore` + `TuiSurface` (`Frame`/`CellGrid`, ANSI buffer, kitty image sink, OSC 22 pointer).
  - **`ui.GuiWindow`** (or `ui.GuiApp(Platform)`) wraps `WindowCore` + `Platform.Window` + `Platform.Renderer` + `Platform.Text` + `DisplayList` + `GlyphAtlas` + `GpuTextureCache`.
- Both expose the exact same `document() *dom.Document`, `ensureLayout()`, `elementFromPoint()`, `pointerAt()`, `dispatchMouseAt()`, `requestPresentation()`, `setAnimationScheduler()`, and widget builders—so `ui/examples/*` scenes only build DOM nodes and can run under either TUI or GUI!

### 4.4 Build System Integration (`ui/build.zig`)
- Add build option `-Dgui=true/false` (default `true` on macOS native builds, `false` when cross-compiling or on platforms without a GUI backend yet).
- When `gui` is enabled on macOS:
  - Compile `app_window.m`, `metal_renderer.m`, `coretext_bridge.m` via `module.addCSourceFiles` with `-fobjc-arc` (Objective-C ARC eliminates manual retain/release leaks in the thin shim!).
  - Link frameworks: `AppKit`, `Metal`, `QuartzCore`, `CoreText`, `CoreGraphics`, `CoreFoundation`.
  - Embed `shaders.metal` via `@embedFile` (compiled via `newLibraryWithSource` at startup, or precompiled to `.metallib` via `xcrun metal` when Xcode toolchain is present—embedding MSL source guarantees `zig build` works even with only Command Line Tools!).
- Keep `zig build test`, `zig build check`, and cross-target CI checks green on Linux/Windows without macOS SDK headers (the `macos/` files are only compiled when `target.result.os.tag == .macos and gui_enabled`).

---

## 5. macOS Implementation Details (AppKit + Metal + CoreText + IME)

### 5.1 AppKit Window & Event Loop (`app_window.m`)
- **Standalone CLI launch without `.app` bundle**:
  - Call `[NSApplication sharedApplication]`, `[NSApp setActivationPolicy:NSApplicationActivationPolicyRegular]`, and `[NSApp activateIgnoringOtherApps:YES]` on startup so `zig build ui-gui-example-hello` immediately opens a focused, interactive macOS window with Dock icon and keyboard focus.
- **Window & View**:
  - `NSWindow` with `NSWindowStyleMaskTitled | Closable | Miniaturizable | Resizable`.
  - Custom `UiMetalView : NSView <NSTextInputClient>` with `wantsLayer = YES` and `makeBackingLayer` returning a `CAMetalLayer`.
  - Track `viewDidChangeBackingProperties` (moving window between Retina 2x and non-Retina 1x displays) and `setFrameSize:` / `windowDidResize:` to update `CAMetalLayer.drawableSize`, `contentsScale`, and `ViewportMetrics`.
  - Use `NSTrackingArea` (`NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect`) for hover and cursor updates.
- **Event Loop & `WorkerIo` Integration**:
  - Install a `CFRunLoopSource0` (or `dispatch_async_f` onto main queue) as `WorkerIo`'s wake callback: whenever a background worker completes an HTTP image fetch, timer, or `MessageChannel` post, it wakes the macOS main run loop, which drains `WorkerIo.dispatch()` and `WindowQueue` tasks.
  - Coalesce `Window.requestPresentation()` with `CVDisplayLink` (or macOS 14+ `CADisplayLink` via `[view displayLinkWithTarget:selector:]`) so multiple DOM mutations in one turn produce at most one layout + Metal submit per vsync.
  - Drive `<spinner>` and GIF animation deadlines via `CFRunLoopTimer` / `WindowQueue` timers wired into `Window.setAnimationScheduler`.

### 5.2 Metal 2D Renderer (`metal_renderer.m` + `shaders.metal`)
A minimal, high-throughput, browser-style batched 2D renderer using **three instanced GPU pipelines** sharing one vertex/projection uniform (`viewport_size`, `scale_factor`):

1. **SDF Quad Pipeline (Backgrounds, Rounded Rects, Borders, Carets, Selection, Dimming)**:
   - One instanced quad per rect/border (`position`, `size`, `fill_color`, `border_color`, `border_widths[4]`, `corner_radii[4]`, `clip_rect`).
   - Fragment shader evaluates exact signed distance field (SDF) for rounded rectangles and anti-aliased borders/outlines in a single draw call—smooth at any DPI without tessellating curves!
   - Also supports straight, dotted, dashed, and curly (sine-wave SDF) underlines/squiggles for diagnostic decorations and IME marked-text underlines.
2. **Glyph Quad Pipeline (Text)**:
   - Two texture atlases managed by `ui/src/text/glyph_atlas.zig` (skyline packer with LRU/epoch eviction when full):
     - **Grayscale Mask Atlas (`MTLPixelFormatR8Unorm`)**: Standard monochrome/antialiased text glyphs tinted by `fg_color` in the fragment shader, blended with standard alpha blending (or dual-source blending if subpixel LCD AA is added later).
     - **Color Atlas (`MTLPixelFormatBGRA8Unorm_sRGB`)**: Apple Color Emoji and color fonts drawn directly without foreground tinting.
   - Each glyph instance carries `{ pos, size, uv_rect, fg_color, atlas_type }`.
3. **Image Quad Pipeline (`<img>` Replaced Elements)**:
   - Draws `MTLPixelFormatBGRA8Unorm_sRGB` / `RGBA8Unorm_sRGB` textures uploaded from `ui/src/image/decode.zig`, with optional rounded-rect SDF clipping (for `border_radius` on images) and `opacity`.
4. **Clipping & Paint Order**:
   - Process `DisplayList` in strict submission order, coalescing consecutive compatible primitives into batches.
   - `push_clip` / `pop_clip` intersect rectangular clips and update `MTLScissorRect` (flushing the current batch only when the scissor rect or pipeline state changes; rounded clip rects use the SDF clip field in the instance shader).
   - Coordinate convention: Top-left origin `(0, 0)` in logical pixels (matching CSS & `BoxTree`), transformed to Metal NDC `[-1, 1]` in the vertex shader.

### 5.3 CoreText Layout & Glyph Rasterization (`coretext_bridge.m` + `text.zig`)
- **Font Resolution & Caching**:
  - Resolve `FontDesc` to `CTFontRef`:
    - Default UI font: `CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size, NULL)` adjusted with `CTFontCreateCopyWithSymbolicTraits` / weight traits (`kCTFontWeightTrait`).
    - Default monospace font: `CTFontCreateUIFontForLanguage(kCTFontUIFontUserFixedPitch, size, NULL)` (SF Mono / Menlo) or explicit named families via `CTFontCreateWithName`.
  - CoreText automatically handles **system font fallback** (CJK, Arabic, Hebrew, Nerd Fonts, Apple Color Emoji) during `CTLine` creation—each `CTRun` reports its actual resolved `CTFontRef` via `kCTFontAttributeName`, which we intern into a compact `u32` `FontId` table for the glyph atlas key!
- **Shaping & Line Breaking**:
  - Build `CFAttributedString` with UTF-16 conversion + UTF-8<->UTF-16 index mapping (needed because CoreText indices are UTF-16 code units while `ui/` DOM strings are UTF-8).
  - For line wrapping: use `CTTypesetterCreateWithAttributedString` + `CTTypesetterSuggestLineBreak` (normal wrapping) / `CTTypesetterSuggestClusterBreak` (for `break-word`/`break-all`/`anywhere`), or integrate run measurements into `text_layout.zig`'s mixed-leaf inline loop when an inline paragraph mixes styled spans and atomic inline boxes.
  - Extract `CTRun`s from `CTLine`: `CTRunGetGlyphs`, `CTRunGetPositions`, `CTRunGetAdvances`, `CTRunGetStringIndices`, and `CTFontGetSymbolicTraits` (detecting `kCTFontTraitColorGlyphs` to route to the BGRA8 color atlas).
  - Compute line metrics from `CTFontGetAscent`, `CTFontGetDescent`, `CTFontGetLeading` (or `CTLineGetTypographicBounds`).
- **Glyph Rasterization**:
  - Cache key: `{ font_id: u32, glyph_id: u16, scale_q4: u8, subpixel_x: u2 }`.
  - On cache miss: query bounding box via `CTFontGetBoundingRectsForGlyphs`, allocate a padded pixel rect in `GlyphAtlas`, render into a scratch `CGBitmapContext` (1-byte alpha-only for monochrome, 4-byte premultiplied BGRA for color emoji) with `CGContextScaleCTM(ctx, scale, scale)` and `CTFontDrawGlyphs`, and upload the sub-rect to Metal via `replaceRegion`.

### 5.4 Native Mouse Cursors (`NSCursor`)
Map every variant of `ui.style.Pointer` to native macOS cursors in `app_window.m`:
- Standard AppKit cursors: `.default` -> `arrowCursor`, `.text` -> `IBeamCursor`, `.vertical_text` -> `IBeamCursorForVerticalLayout`, `.pointer` -> `pointingHandCursor`, `.crosshair` -> `crosshairCursor`, `.grab` -> `openHandCursor`, `.grabbing` -> `closedHandCursor`, `.not_allowed` / `.no_drop` -> `operationNotAllowedCursor`, `.copy` -> `dragCopyCursor`, `.alias` -> `dragLinkCursor`, `.ew_resize` / `.e_resize` / `.w_resize` -> `resizeLeftRightCursor` / `resizeRightCursor` / `resizeLeftCursor`, `.ns_resize` / `.n_resize` / `.s_resize` -> `resizeUpDownCursor` / `resizeUpCursor` / `resizeDownCursor`.
- Diagonal resize & zoom/help cursors: use macOS 15+ `NSCursor` class methods (`frameResizeCursorFromPosition:inDirections:`, `zoomInCursor`, `zoomOutCursor`) where available with safe runtime `respondsToSelector:` fallback to `arrowCursor`.
- Update cursor only when `Window.pointer` changes (same diffing discipline as TUI's `pointer.State`) and reapply inside `-[UiMetalView cursorUpdate:]` so AppKit doesn't reset it on tracking boundary crossings.

### 5.5 Native Caret & IME Input Pipeline (`NSTextInputClient`)
Proper CJK / dead-key / press-and-hold / emoji-picker input requires faithful Browser-like ordering between DOM keyboard events and AppKit's `NSTextInputContext`:

1. **Event Flow on `-[UiMetalView keyDown:(NSEvent *)event]`**:
   - Build a `ui.KeyEvent` with physical `code`, DOM `key`, `modifiers` (including `meta`), `repeat`, and `is_composing = hasMarkedText`.
   - Dispatch DOM `key_down` first.
   - If the DOM listener called `event.preventDefault()` (e.g., `Cmd+S`, `Cmd+P`, `Escape` closing a menu) **and** no IME composition is active, stop—do not feed to `interpretKeyEvents:`.
   - Otherwise call `[self interpretKeyEvents:@[event]]`, which drives `NSTextInputClient`:
     - **`setMarkedText:selectedRange:replacementRange:`**: Fires DOM `composition_start` (if not already composing) + `composition_update` with the preedit UTF-8 string and selected subrange. `InputBox` displays the marked text inline with an underline (thick underline on the active clause, thin underline on remaining preedit) and updates its caret rect.
     - **`insertText:replacementRange:`**: If composing, commits text and fires `composition_end`; otherwise delivers text input (`before_input` / `Key.text`) to the focused control.
     - **`unmarkText`**: Ends active composition without changing committed text (`composition_end`).
     - **`doCommandBySelector:`**: Maps standard macOS editing selectors (`insertNewline:`, `deleteBackward:`, `moveLeft:`, `moveWordForward:`, `cancelOperation:`, etc.) if not already handled by DOM `key_down` default actions.
2. **Candidate Window Placement (`firstRectForCharacterRange:actualRange:`)**:
   - Queries Zig `Document.textInputState()` for the active caret / marked-range `Rect` in viewport logical coordinates.
   - Converts top-left `ui` coordinates -> flipped `NSView` -> `NSWindow` (`convertRect:toView:nil`) -> macOS screen coordinates (`[window convertRectToScreen:]`).
   - Result: Pinyin/Kana/Hangul candidate popups, macOS accent popovers, and the `Cmd+Ctrl+Space` emoji picker anchor pixel-accurately beneath the active text caret!
3. **Focus Changes & Window Blur**:
   - When `Document.focus()` changes or `windowDidResignKey:` fires, call `[[self inputContext] discardMarkedText]` and dispatch `composition_end` so stale preedit text never leaks into another input or stays stranded.
4. **Native Caret Rendering**:
   - Focused text controls (`InputBox` and future editor surfaces) publish their caret in logical coordinates (derived via `TextEngine.caretOffsetForByte`, not integer cell column).
   - `Window` drives a standard OS blink timer (~500ms, reset on every keystroke/edit, suppressed when window is unfocused) and emits `draw_caret` into the `DisplayList`.

---

## 6. Target Feature Matrix: `example-todo` & `example-markdown`

Using `ui/examples/todo.zig` and `ui/examples/markdown.zig` as the first two vertical-slice targets keeps every phase grounded in real scenes and exposes concrete TUI assumptions right away:

| Target Example | Engine Features Exercised | Specific TUI Coupling to Adapt Cleanly |
| --- | --- | --- |
| **`todo`** (`ui/examples/todo.zig`) | Flex column/row layout, `position: .absolute`, `overflow: .hidden`, bold/dim/strikethrough text, hover & focus highlights, Tab/Shift-Tab sequential focus, click & double-click editing, wheel scrolling, **`ui.InputBox`** (placeholder, caret, selection, undo/redo, Enter/Escape, **IME composition**, copy/paste). | `todo.zig`'s `App.run()` is a raw-mode TTY `poll` loop, while `todoGalleryExample()` (`common.Example`) is already a pure DOM builder. The GUI runner (`gui-example-todo`) will host `todoGalleryExample()` directly. Also wire `InputBox.on_copy`/`on_paste` to `NSPasteboard` and ensure `wrappedRows` / `row_text_width` work cleanly with logical cell-grid metrics in GUI mode. |
| **`markdown`** (`ui/examples/markdown.zig`) | Full semantic DOM (`h1`–`h6`, `p`, `strong`, `em`, `del`, `code`, `pre`, `a`, `br`, `hr`, `blockquote`, nested `ul`/`ol`/`li` with markers, `table`/`thead`/`tbody`/`tr`/`th`/`td` with borders, `<details>/<summary>` disclosure + `.toggle` event), **`ui.ScrollView`** (wheel + thumb drag + pointer capture + dynamic `setContentSize`), **`ui.Checkbox`**, **`ui.CopyButton`** (hover-revealed + clipboard write), inline `data:image/svg+xml` **`<img>`** (LunaSVG -> GPU texture), **`user_select = .text`** (drag + double/triple-click selection + copy), **`pointer` shapes** (`.text` / `.default`). | Line 153 gates inline SVG `<img>` creation on `scene.images.enabled()` (currently a kitty `ui.image.Runtime` check). Replace with a backend-neutral `doc.supportsImages()` query so GUI automatically loads and renders the Linux/macOS/Windows SVG icons. Wire `doc.selection_clipboard` to `NSPasteboard` so both drag-selection `Cmd+C` and `CopyButton` work natively. |

---

## 7. Phased Implementation Plan (Todo & Markdown First)

Each phase lands in small, atomic, reviewable commits while keeping `zig build test`, `zig build ui-test`, and `zig build check-workbench` green at every step.

### Phase 0: Core Engine Prep & TUI Decoupling (No Behavior Change)
**Goal**: Prepare `ui/` internals for dual backends with zero observable TUI changes.
1. **Viewport & Units**:
   - Add `Color.a: u8 = 255` and `Dimension.px: f32`.
   - Add `ViewportMetrics` to `Document` (keeping `cols`/`rows` synced for TUI; add `Document.supportsImages()`).
   - Move `CursorShape` out of `terminal/screen.zig` into `style/style.zig` (re-exporting in `screen.zig`).
2. **Typography & GUI Style Fields**:
   - Add `FontFamilyId`, `FontWeight`, `FontStyle`, `LineHeight`, `CornerRadii`, `opacity` to `Style`, `StoredStyle`, and `ComputedStyle` (keeping TUI defaults and `StyleMask` fast paths intact).
   - Add `Document.registerFontFamily` / default family IDs (`.system_ui`, `.monospace`).
3. **Event Model Upgrades**:
   - Add `Modifiers.meta`, `KeyEvent.repeat`, `KeyEvent.is_composing`, `Listener.key_up`, `CompositionEvent` (`composition_start`/`update`/`end`), and fractional `MouseEvent` coordinates (`client_x`/`client_y`) + pixel wheel deltas.
4. **Backend-Neutral Image Store**:
   - Extract kitty upload/placement state out of `ui/src/image/loader.zig` into `ui/src/terminal/image_sink.zig` behind an `ImageSink` interface so `loader.Store` only manages fetch/cache/decode/animation frames.
- **Verification**: `zig build ui-test && zig build test && zig build check-workbench` — 100% green, no benchmark regressions (`zig build ui-bench`).

### Phase 1: TextEngine, Paint Traversal Split & Display List
**Goal**: Decouple layout text measurement and paint traversal from terminal cells, and prove the GUI data pipeline headlessly.
1. **`TextEngine` Interface & `CellShaper`**:
   - Create `ui/src/text/engine.zig` and `ui/src/text/cell_shaper.zig`.
   - Route `layout.zig`, `text_layout.zig`, `table.zig`, and `selection.zig` through `TextEngine` instead of calling `doc.measure_width` directly.
   - Extend `TextFragment` with `height`, `baseline`, and optional `shaped_run_index`.
2. **Paint Traversal & `DisplayList`**:
   - Split `ui/src/render/paint.zig` into shared `render/paint_tree.zig` (comptime `Painter` sink) + `render/cell_painter.zig` (TUI) + `render/display_list.zig` (GUI IR).
   - Ensure TUI `CellPainter` remains allocation-free and passes all existing visual/grid tests.
3. **Window Core & Comptime Platform Skeleton**:
   - Extract shared `WindowCore` from `ui/src/window.zig` (document, `BoxTree`, hit-testing, hover, pointer capture, modal layers, spinners, presentation scheduling).
   - Add `ui/src/platform/platform.zig`, `types.zig`, and `platform/headless/backend.zig`.
   - Add headless unit tests verifying `DisplayList` output on both the `todo` and `markdown` DOM trees (boxes, flex, tables, borders, clips, text runs, images, hover, caret).
- **Verification**: All TUI tests + new headless `DisplayList` tests pass on macOS, Linux, and Windows.

### Phase 2: macOS AppKit Window + Metal Rendering + CoreText Text
**Goal**: Open a single native macOS window that lays out and renders real `ui` scenes (boxes, borders, rounded corners, clipping, and crisp Retina CoreText text) via Metal.
1. **Build Wiring**:
   - Add `-Dgui` option to `ui/build.zig`, compile `app_window.m`, `metal_renderer.m`, `coretext_bridge.m` with `-fobjc-arc`, and link Apple frameworks.
2. **AppKit Shell (`app_window.m` + `backend.zig`)**:
   - `NSApplication` (`.regular` activation policy), `NSWindow`, `UiMetalView` (`CAMetalLayer`), Retina `backingScaleFactor`, live resize, focus/blur, `WorkerIo` `CFRunLoop` wake, and `CVDisplayLink` frame pacing.
3. **CoreText Shaping & Glyph Atlas (`coretext_bridge.m` + `macos/text.zig` + `glyph_atlas.zig`)**:
   - Font resolution (`CTFont`), system fallback (Latin, CJK, emoji, Nerd Font/Codicon icons), `CTTypesetter`/`CTLine` shaping with UTF-8 <-> UTF-16 index mapping, caret offset & hit-test queries.
   - Skyline-packed R8 (monochrome) and BGRA8 (color emoji) glyph atlases rasterized via `CGBitmapContext` at device scale.
4. **Metal Renderer (`metal_renderer.m` + `shaders.metal` + `metal.zig`)**:
   - SDF quad pipeline (fills, rounded corners, borders, rules, underlines/strikethrough/squiggles, carets, scissor clipping) + Glyph quad pipeline (R8 tinted + BGRA8 color).
- **Verification**: Both `todo` and `markdown` scenes render cleanly in a native macOS Retina window (static view + smooth live resize, zero leaks under `DebugAllocator`).

### Phase 3: Milestone 1 — Fully Interactive `example-todo` (Input, Caret & macOS IME)
**Goal**: Make `zig build ui-gui-example-todo` a complete, native-feeling macOS app.
1. **Shared GUI Example Runner (`ui/examples/gui_common.zig`)**:
   - Hosts any `common.Example` (starting with `todoGalleryExample`) on `ui.GuiWindow` + `WorkerIo` without duplicating scene code.
2. **Mouse, Focus & Cursors**:
   - Wire `NSEvent` mouse down/move/up, `clickCount` -> `MouseEvent.detail` (double-click to edit a todo), smooth trackpad & wheel scrolling, and `Window.pointer` -> `NSCursor`.
3. **Keyboard, Native Caret & macOS IME (`NSTextInputClient`)**:
   - Map macOS virtual keycodes -> DOM `KeyEvent` (`meta`/Cmd, `key_up`, `repeat`, `Cmd+Q` quit, `Cmd+C`/`Cmd+V`/`Cmd+X`/`Cmd+A`/`Cmd+Z` editing shortcuts via `NSPasteboard`).
   - Implement `NSTextInputClient` (`keyDown:` -> DOM `key_down` -> `interpretKeyEvents:` -> `setMarkedText:` / `insertText:` / `unmarkText` / `doCommandBySelector:`) and `firstRectForCharacterRange:` for candidate window placement.
   - Update `ui.InputBox` to handle `CompositionEvent` (inline marked-text underline, clean undo grouping) and publish its logical caret rect for blinking caret rendering and IME anchoring.
- **Verification**: `zig build ui-gui-example-todo` supports typing English, macOS accent press-and-hold, Chinese Pinyin / Japanese / Korean IME with properly anchored candidate popup, Tab navigation, clicking checkboxes/filters/delete, double-click row editing, copy/paste, scrolling, and resizing.

### Phase 4: Milestone 2 — Fully Interactive `example-markdown` (Scroll, Tables, SVG Images, Selection & Copy)
**Goal**: Make `zig build ui-gui-example-markdown` fully functional with rich typography, inline images, smooth scrolling, and native text selection.
1. **GPU Image Texture Pipeline (`backend/gui/texture_cache.zig` + Metal Image Pipeline)**:
   - Upload decoded PNG/RGBA images (including LunaSVG-rasterized inline `data:image/svg+xml` icons in `markdown.zig` and animated GIF frames) to `MTLTexture` and render via the Metal image quad pipeline.
   - Switch `markdown.zig` from `scene.images.enabled()` to `doc.supportsImages()`.
2. **Rich Semantic Layout & Painting in GUI**:
   - Verify & polish `h1`–`h6` typography scale, `blockquote` border, `hr` rule, `ul`/`ol`/`li` markers, `table` borders & auto-sized columns, `<pre>`/`<code>` monospace styling, `<details>/<summary>` disclosure click & re-layout, `ui.Checkbox`, and hover-revealed `ui.CopyButton`.
3. **`ScrollView` & Smooth Trackpad Scrolling**:
   - Ensure `ui.ScrollView` handles pixel-smooth wheel deltas, pointer-captured thumb dragging, and dynamic `setContentSize` on `<details>` toggle.
4. **Proportional Text Selection & Clipboard**:
   - Update `ui/src/dom/selection.zig` to map logical pointer coordinates through `TextEngine.byteIndexForX` / `caretOffsetForByte` for accurate drag selection, double-click word, and triple-click paragraph selection across styled runs, wrapped lines, lists, and tables.
   - Connect `doc.selection_clipboard` to `NSPasteboard` so `Cmd+C` and `CopyButton` copy cleanly to the macOS clipboard.
- **Verification**: `zig build ui-gui-example-markdown` renders Quick Open with crisp SVG platform icons, collapsible `Full-Markdown.md`, GFM tables, lists, blockquotes, hover-to-copy code blocks, smooth scrolling, accurate text selection + `Cmd+C`, and proper I-beam/default cursors.

### Phase 5: Remaining Gallery Examples & `minecode` Workbench Readiness
**Goal**: Generalize from `todo` + `markdown` to the rest of `ui/examples/` and prepare the `minecode` GUI host boundary.
1. **Full Gallery in GUI (`zig build ui-gui-examples`)**:
   - Verify `gallery.zig`, `select`, `context_menu`, `image` (remote animated GIF via `WorkerIo`), `spinner`, `icons`, `cjk`, `wrap`, `flex_*`, and `borders` in GUI mode.
2. **GUI Stylesheet Convention**:
   - Document how `*_css.zig` sheets can provide `.px` / font declarations (or comptime TUI/GUI style variants as anticipated in `docs/css.md`).
3. **Host Boundary Contract for `minecode`**:
   - Define the minimal GUI host surface (`src/gui/` or `src/vs/workbench/electron-browser/`) that mounts the existing DOM+CSS workbench onto `ui.GuiWindow` (building directly on the completed `docs/dom-css-migration-plan.md`).

---

## 8. Future Cross-Platform Extension Blueprint (Linux & Windows)

Because the engine core only talks to `ui/src/platform/platform.zig`, adding Linux and Windows requires implementing only the four `Platform` structs with zero changes to `dom/`, `style/`, `layout/`, or `render/paint_tree.zig`:

| Platform | Window & Event Loop (`App`, `Window`) | GPU Renderer (`Renderer`) | Text Shaping & Raster (`Text`) | Cursor & IME |
| --- | --- | --- | --- | --- |
| **macOS (Phase 2–4)** | AppKit (`NSApplication`, `NSWindow`, `NSView`, `CFRunLoop`, `CVDisplayLink`) | Metal (`CAMetalLayer`, MSL shaders) | CoreText + CoreGraphics (`CTFont`, `CTLine`, `CGBitmapContext`) | `NSCursor`, `NSTextInputClient` |
| **Linux (Future)** | Wayland (`wayland-client` + `xdg-shell` + `epoll` wake) / X11 fallback | Vulkan (or OpenGL ES 3 / wgpu) consuming the same `DisplayList` | HarfBuzz + FreeType + Fontconfig (with existing `GlyphAtlas` packer) | `wp_cursor_shape_v1` / Xcursor, `zwp_text_input_v3` (Wayland) / XIM/IBus |
| **Windows (Future)** | Win32 (`CreateWindowExW`, `MsgWaitForMultipleObjectsEx` wake, `DwmFlush`/DXGI vsync) | Direct3D 11 or 12 (HLSL equivalent of `shaders.metal`) | DirectWrite (`IDWriteTextLayout` / `IDWriteGlyphRunAnalysis`) | `LoadCursorW`, Text Services Framework (TSF) / IMM32 |

---

## 9. Testing & Verification Strategy

1. **Zero TUI Regression**:
   - Every phase must pass `zig build ui-test`, `zig build test`, `zig build check-workbench`, and `zig build ui-bench` (tracking TUI frame latency and memory so `StoredStyle`/`BoxTree` additions stay within budget).
2. **Cross-OS Headless GUI Tests (Linux, macOS, Windows CI)**:
   - Use `platform/headless/backend.zig` (deterministic mock font metrics + headless `DisplayList` capture) to unit-test:
     - `.px` / `.cells` / `%` unit resolution and DPI scaling
     - Proportional inline wrapping, baseline alignment, ellipsis, and hit-testing
     - `DisplayList` command order, scissor clip stack, z-index, hover, opacity, and caret placement
     - IME state machine (`composition_start` -> `update` -> `end`, blur cancellation, undo grouping)
     - `GlyphAtlas` packing, eviction, and coordinate mapping
3. **macOS Native Tests & Interactive Verification**:
   - Headless CoreText unit tests (runs on macOS CI without a GUI session): verify `CTFont` fallback (Latin + CJK + Emoji), UTF-8 <-> UTF-16 index round-tripping, `CTLine` shaping, glyph rasterization non-empty bitmaps, and caret hit-testing.
   - Offscreen Metal render tests (using `MTLTexture` render target on macOS when a Metal device is available): submit a `DisplayList`, read back pixels, and assert expected background/border/glyph coverage.
   - Manual interactive checklist for macOS GUI examples: Retina/non-Retina monitor drag, live window resize, trackpad smooth scroll, cursor shapes, CJK/Emoji IME candidate popup positioning, and `DebugAllocator` leak-free shutdown.

---

## 10. Key Architectural Risks & Mitigations

- **Risk: UTF-8 (`ui`) vs UTF-16 (`CoreText` / `NSTextInputClient`) index mismatch** (especially with CJK 3-byte sequences and Emoji surrogate pairs).
  - *Mitigation*: Centralize conversion in a dedicated, thoroughly fuzzed/unit-tested `utf8_utf16.zig` helper inside `platform/macos/`; assert every CoreText/IME offset maps back to a valid UTF-8 codepoint boundary before entering `dom/` or `InputBox`.
- **Risk: TUI performance or memory regression from GUI style/layout fields.**
  - *Mitigation*: Keep font/border-radius/opacity out of `CompactPaint` (used by editor token spans), gate optional GUI fields behind `StyleMask` bits, and keep `CellPainter` comptime-specialized with zero `DisplayList` allocation on the TUI path.
- **Risk: Blocking `NSApplication` run loop vs `WorkerIo` fibers.**
  - *Mitigation*: Never block the macOS main thread on file/network I/O; keep `WorkerIo` running fibers cooperatively on the main thread when woken via `CFRunLoopSource0`, while blocking operations run on `WorkerIo`'s backing thread pool—the exact same concurrency model TUI already uses with `HostLoop`.
- **Risk: Cross-compilation breakage in CI (`zig build ui-check` for Linux/Windows).**
  - *Mitigation*: Gate all Objective-C sources, Metal shaders, and Apple frameworks strictly behind `target.result.os.tag == .macos and gui_enabled` in `ui/build.zig`, and verify cross-target compilation on every phase.
