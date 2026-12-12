//! The editor view, rendered through the standalone `ui` library.
//!
//! This replaces the hand-written `Screen`/`render.zig` path with a
//! `ui.Document`: one absolutely positioned element per view line, a gutter
//! element, inline token runs painted by `viewLineRenderer`, a status bar and a
//! hardware cursor cell. It is a deliberate terminal adaptation of
//! `src/vs/editor/browser/view/`, not a literal port: the browser view parts
//! (viewLayer, viewLines, selections, cursors) are collapsed into this file
//! until the view model is ported.
//!
//! The visible editor root receives keyboard focus. Terminal key decoding and
//! hardware cursor output replace the browser edit context.
//!
//! Editor view events schedule a render through the ported `View`. The
//! terminal flushes it on paint, including for unfocused views of a shared
//! model. The retained line window and chrome parts update in place;
//! `Document.clear` is only used when the document is created or reset.
//! The vertical scroll position comes from the editor's
//! line-granular `ViewLayout` (upstream `viewLayout.ts`), and the render pass
//! uses the ported `ViewLines` window instead of forcing a full line pass. The
//! view also owns the terminal mouse adaptation: click/drag caret placement,
//! drag selection, click synthesis and the scrollbar-owned wheel path.
//!
//! Retained bookkeeping is terminal-specific: `syncBoxes` bounds the box
//! arena, while the UI library bounds its per-solve layout scratch in
//! `BoxTree.layoutSubtree`. `BoxTree.rebuildSubtree` refreshes an element's
//! style and inherited pointer itself, so the retained adapter does not issue
//! a zero-delta translation afterwards.
//!
//! Find, bracket, word and hover ranges are materialized as `TextModel`
//! decorations by `ModelDecorationSink` or by the view's bracket pass.
//! `TerminalViewHost` resolves them through the ported `ViewModelDecorations`,
//! and the ported `ViewLine` filters/clips them and exposes the merged inline
//! classes; this file maps those classes to terminal cell flags. Range
//! decorations that carry only a `className` (marker squiggles, the Problems
//! range highlight) come from the ported `DecorationsOverlay` instead: the host
//! maps their visible cell ranges to the same flags, which paint the diagnostic
//! squiggle underline styles. Bracket colorization classes
//! (`bracket-highlighting-N` and `unexpected-closing-bracket`) become cell
//! foregrounds here instead of the CSS color rules the browser renderer would
//! apply.
//!
//! Selections are the terminal replacement for `SelectionsOverlay` plus
//! `selections.css`: the selected cells get the theme
//! `editor.selectionBackground` (composited because cells have no alpha) and
//! their glyphs are blended toward it, since a cell cannot alpha-composite the
//! browser's selection layer over the text. High-contrast themes use the opaque
//! `editor.selectionForeground` instead. Decoration flags are applied after the
//! selection, matching the browser layer order (`SelectionsOverlay` before
//! `DecorationsOverlay`). Translucent decoration colors are composited over
//! the selection background, so an occurrence highlight blends with the
//! selected cells instead of hiding them; an opaque decoration color would
//! erase the selection on a single cell background, so the selection keeps
//! the cell there. The old ANSI reverse-video paint is gone: inverse cells
//! made an indentation guide's overlay glyph fall out of the selection band
//! and read as a black line.
//!
//! The ported `IndentGuidesOverlay` owns the guide assembly (indentation,
//! bracket pairs and the active scope); this file maps its class names to theme
//! colors and paints them as dim `│` cells over the leading whitespace.
//! Vertical bracket-pair guides and the active indentation/bracket scope use
//! brighter colors. A visible-whitespace marker keeps its cell: a `·` or a
//! one-cell tab's `→` replaces a guide that shares the cell, while a wider tab
//! keeps the guide and repeats the arrow in the next (padding) cell. Horizontal
//! guide segments are not terminal cells, so they are not painted.
//!
//! The right edge of the text area reserves two cells that double as the
//! overview ruler and the scrollbar. Marker ranges project onto text rows
//! instead of canvas pixels, so several document lines can share a row. The
//! scrollbar thumb is painted after the markers in the same cells, so it covers
//! them on the rows it occupies, matching the terminal rendering of the
//! browser's overlapping overview-ruler and slider layers.
const ViewBinding = @import("../vs/editor/browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const folding_contribution = @import("../vs/editor/contrib/folding/browser/folding.zig").FoldingController;

const editor_all = @import("../vs/editor/editor.all.zig");
const std = @import("std");
const ui = @import("ui");
const cellMetrics = @import("./cellMetrics.zig");

const Editor = @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const terminal_decorations = @import("../vs/editor/browser/widget/codeEditor/terminalModelDecorations.zig");
const editor_view = @import("../vs/editor/browser/widget/codeEditor/terminalEditorView.zig");
const TerminalViewHost = @import("../vs/editor/browser/widget/codeEditor/terminalViewHost.zig").TerminalViewHost;
const tokenization = @import("../vs/editor/common/tokenizationRegistry.zig");
const CursorState = @import("../vs/editor/common/cursorCommon.zig").CursorState;
const Position = @import("../vs/editor/common/core/position.zig").Position;
const Range = @import("../vs/editor/common/core/range.zig").Range;
const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
const line_renderer = @import("../vs/editor/common/viewLayout/viewLineRenderer.zig");
const editorBrowser = @import("../vs/editor/browser/editorBrowser.zig");
const editor_css = @import("../vs/editor/browser/editorCss.zig");
const editor_contrib_css = @import("../vs/editor/contrib/editorContribCss.zig");
const decorationsOverviewRuler = @import("../vs/editor/browser/viewParts/overviewRuler/decorationsOverviewRuler.zig");
const model_module = @import("../vs/editor/common/model.zig");
const ModelDeltaDecoration = model_module.ModelDeltaDecoration;
const ModelDecorationOptions = model_module.ModelDecorationOptions;
const OverviewRulerLane = model_module.OverviewRulerLane;
const MarkerService = @import("../vs/platform/markers/common/markerService.zig").MarkerService;
const MarkerDecorationsService = @import("../vs/editor/common/services/markerDecorationsService.zig").MarkerDecorationsService;
const markers_mod = @import("../vs/platform/markers/common/markers.zig");
const computeIndentLevel = @import("../vs/editor/common/model/utils.zig").computeIndentLevel;
const rulers_mod = @import("../vs/editor/browser/viewParts/rulers/rulers.zig");
const scroll_decoration = @import("../vs/editor/browser/viewParts/scrollDecoration/scrollDecoration.zig");
const overlay_widgets_mod = @import("../vs/editor/browser/viewParts/overlayWidgets/overlayWidgets.zig");
const mouse_target = @import("../vs/editor/browser/controller/mouseTarget.zig");
const mouse_handler_mod = @import("../vs/editor/browser/controller/mouseHandler.zig");
const TerminalMouseHandler = mouse_handler_mod.TerminalMouseHandler;
const content_widgets_mod = @import("../vs/editor/browser/viewParts/contentWidgets/contentWidgets.zig");
const margin_mod = @import("../vs/editor/browser/viewParts/margin/margin.zig");
const view_line_mod = @import("../vs/editor/browser/viewParts/viewLines/viewLine.zig");
const ViewLine = view_line_mod.ViewLine;
const view_lines_mod = @import("../vs/editor/browser/viewParts/viewLines/viewLines.zig");
const ViewLines = view_lines_mod.ViewLines;
const ViewOverlayWidgets = overlay_widgets_mod.ViewOverlayWidgets;
const ViewContentWidgets = content_widgets_mod.ViewContentWidgets;
const ContentWidgetEntry = content_widgets_mod.ContentWidgetEntry;
const view_events = @import("../vs/editor/common/viewEvents.zig");
const editor_options = @import("../vs/editor/common/config/editorOptions.zig");
const terminal_editor_config = @import("../vs/editor/browser/config/terminalEditorConfiguration.zig");
const theme_colors_mod = @import("../vs/workbench/browser/themeColors.zig");
const SuggestController = @import("../vs/editor/contrib/suggest/browser/suggestController.zig").SuggestController;
const theme_mod = @import("../vs/platform/theme/common/theme.zig");

const gutter_color = [3]u8{ 110, 110, 110 };
const continuation_color = [3]u8{ 90, 90, 90 };
const tilde_color = [3]u8{ 70, 70, 70 };
const indent_guide_color = [3]u8{ 60, 62, 64 };
const indent_guide_active_color = [3]u8{ 96, 100, 104 };
/// Upstream `viewLines.css` paints visible whitespace with
/// `editorWhitespace.foreground`. Themes that do not define it fall back here
/// to the default foreground faded over the editor background, so whitespace
/// is one dim color everywhere instead of the surrounding token color.
const whitespace_foreground_id = "editorWhitespace.foreground";
const whitespace_fallback_alpha = 0.3;
const bracket_guide_ids = [_][]const u8{
    "editorBracketPairGuide.background1",
    "editorBracketPairGuide.background2",
    "editorBracketPairGuide.background3",
    "editorBracketPairGuide.background4",
    "editorBracketPairGuide.background5",
    "editorBracketPairGuide.background6",
};
const bracket_guide_active_ids = [_][]const u8{
    "editorBracketPairGuide.activeBackground1",
    "editorBracketPairGuide.activeBackground2",
    "editorBracketPairGuide.activeBackground3",
    "editorBracketPairGuide.activeBackground4",
    "editorBracketPairGuide.activeBackground5",
    "editorBracketPairGuide.activeBackground6",
};
const indent_guide_ids = [_][]const u8{
    "editorIndentGuide.background1",
    "editorIndentGuide.background2",
    "editorIndentGuide.background3",
    "editorIndentGuide.background4",
    "editorIndentGuide.background5",
    "editorIndentGuide.background6",
};
const indent_guide_active_ids = [_][]const u8{
    "editorIndentGuide.activeBackground1",
    "editorIndentGuide.activeBackground2",
    "editorIndentGuide.activeBackground3",
    "editorIndentGuide.activeBackground4",
    "editorIndentGuide.activeBackground5",
    "editorIndentGuide.activeBackground6",
};

/// Upstream `ColorProvider.getInlineClassNameOfLevel` colors
/// `bracket-highlighting-N` with `colorValues[N % colorValues.length]`, where
/// `colorValues` is the active theme's non-transparent
/// `editorBracketHighlight.foreground1..6` list. VS Code registers defaults
/// for those ids; the terminal's color registry does not, so the default
/// palettes below stand in for the scheme-specific registrations.
const bracket_highlight_ids = [_][]const u8{
    "editorBracketHighlight.foreground1",
    "editorBracketHighlight.foreground2",
    "editorBracketHighlight.foreground3",
    "editorBracketHighlight.foreground4",
    "editorBracketHighlight.foreground5",
    "editorBracketHighlight.foreground6",
};
const dark_bracket_highlight_colors = [_][3]u8{
    .{ 255, 215, 0 },
    .{ 218, 112, 214 },
    .{ 23, 159, 255 },
};
const light_bracket_highlight_colors = [_][3]u8{
    .{ 4, 49, 250 },
    .{ 49, 147, 49 },
    .{ 123, 56, 20 },
};
const hc_dark_bracket_highlight_colors = [_][3]u8{
    .{ 255, 215, 0 },
    .{ 218, 112, 214 },
    .{ 135, 206, 250 },
};
const dark_unexpected_bracket_color = [3]u8{ 210, 20, 21 };
const light_unexpected_bracket_color = [3]u8{ 255, 65, 65 };
const hc_dark_unexpected_bracket_color = [3]u8{ 255, 50, 50 };
const hc_light_unexpected_bracket_color = [3]u8{ 181, 32, 13 };

fn overviewRulerLaneFromModel(lane: OverviewRulerLane) decorationsOverviewRuler.Lane {
    return switch (lane) {
        .Left => .left,
        .Center => .center,
        .Right => .right,
        .Full => .full,
    };
}
const current_line_background = [3]u8{ 32, 32, 36 };
/// Upstream defaults `editorCursor.foreground` (and the multi-cursor ids that
/// fall back to it) to a light gray. The terminal paints the primary caret as
/// a hardware block, so secondary blocks use the same cursor color family.
const cursor_foreground_fallback = [3]u8{ 200, 200, 200 };
const cursor_background_fallback = [3]u8{ 30, 30, 30 };
/// Secondary blocks dim the cursor color over the editor background because a
/// cell has no alpha channel.
const secondary_cursor_dim_alpha: f32 = 0.7;

pub const ConfigurationListener = editor_view.ConfigurationListener;
pub const Cell = editor_view.Cell;

const GuideSpec = struct {
    row: usize,
    col: usize,
    color: [3]u8,
};

const DecorationOwner = terminal_decorations.DecorationOwner;

const CellFlag = struct {
    const normal: u32 = 0;
    const selected: u32 = 1 << 0;
    const secondary_cursor: u32 = 1 << 1;
    const find_match: u32 = 1 << 2;
    const current_find_match: u32 = 1 << 3;
    const find_scope: u32 = 1 << 4;
    const bracket_match: u32 = 1 << 5;
    const hover_highlight: u32 = 1 << 6;
    const word_highlight_text: u32 = 1 << 7;
    const word_highlight: u32 = 1 << 8;
    const word_highlight_strong: u32 = 1 << 9;
    const snippet_placeholder: u32 = 1 << 10;
    const finish_snippet_placeholder: u32 = 1 << 11;
    const value_set_replacement: u32 = 1 << 12;
    const search_range_highlight: u32 = 1 << 13;
    const diagnostic_error: u32 = 1 << 14;
    const diagnostic_warning: u32 = 1 << 15;
    const diagnostic_info: u32 = 1 << 16;
    const diagnostic_hint: u32 = 1 << 17;
    /// `.squiggly-unnecessary`: the main dashed/dim hint decoration.
    const diagnostic_unnecessary: u32 = 1 << 18;
    /// `.squiggly-inline-deprecated`: the inline line-through tag.
    const diagnostic_deprecated: u32 = 1 << 19;
    const char_insert: u32 = 1 << 20;
    const char_delete: u32 = 1 << 21;
    /// `.squiggly-inline-unnecessary`: the inline opacity/dim tag.
    const diagnostic_inline_unnecessary: u32 = 1 << 22;
    const search_editor_match: u32 = 1 << 23;
    const inline_deleted_text: u32 = 1 << 24;
    const diff_deleted_selection: u32 = 1 << 25;
    const symbol_highlight: u32 = 1 << 26;
    const quickfix_highlight: u32 = 1 << 27;
    const selection_flash: u32 = 1 << 28;
};

const find_match_background = [3]u8{ 80, 70, 20 };
const current_find_match_background = [3]u8{ 200, 120, 0 };
const current_find_match_foreground = [3]u8{ 0, 0, 0 };
const find_scope_background = [3]u8{ 40, 50, 70 };
const bracket_match_background = [3]u8{ 45, 80, 55 };
const bracket_match_foreground = [3]u8{ 235, 255, 235 };
/// Upstream's `editor.hoverHighlightBackground` (#264f7840) is translucent.
/// Cells have no alpha, so this is the dark-theme color composited over the
/// editor background, keeping the text readable.
const hover_highlight_background = [3]u8{ 32, 42, 52 };
/// `editor.wordHighlightBackground` / `wordHighlightTextBackground`
/// (#575757B8) and `wordHighlightStrongBackground` (#004972B8), composited
/// over the dark editor background because cells have no alpha.
const word_highlight_background = [3]u8{ 71, 71, 71 };
const word_highlight_strong_background = [3]u8{ 8, 61, 91 };
/// Snippet placeholder decorations are CSS backgrounds upstream. Cells have
/// no alpha, so these are composited over the dark editor background.
const snippet_placeholder_background = [3]u8{ 52, 58, 68 };
const finish_snippet_placeholder_background = [3]u8{ 66, 56, 42 };
const search_range_highlight_background = [3]u8{ 48, 54, 66 };
const diagnostic_error_color = [3]u8{ 241, 76, 76 };
const diagnostic_warning_color = [3]u8{ 204, 167, 0 };
const diagnostic_info_color = [3]u8{ 55, 148, 255 };
const diagnostic_hint_color = [3]u8{ 138, 138, 138 };

/// Fallbacks for the selection paint. Upstream registers
/// `editor.selectionBackground` (dark `#264F78`, light `#ADD6FF`, hcDark
/// `#f3f518`, hcLight `#0F4A85`) and `editor.selectionForeground` (hcDark
/// `#000000`, hcLight `#FFFFFF`) as color-registry defaults; those defaults are
/// not ported, so the view keeps its own literals, like the other paint colors.
/// The default themes do not define the selection ids in their JSON.
const selection_background_dark = [3]u8{ 0x26, 0x4F, 0x78 };
const selection_background_light = [3]u8{ 0xAD, 0xD6, 0xFF };
const selection_background_hc_dark = [3]u8{ 0xF3, 0xF5, 0x18 };
const selection_background_hc_light = [3]u8{ 0x0F, 0x4A, 0x85 };
const selection_foreground_hc_dark = [3]u8{ 0x00, 0x00, 0x00 };
const selection_foreground_hc_light = [3]u8{ 0xFF, 0xFF, 0xFF };
/// Plain editor text without a token color is the terminal default; the theme's
/// `editor.foreground` replaces it only where the selection paint needs an
/// explicit RGB (the fallback matches `ThemeColors.init`).
const default_text_color = [3]u8{ 204, 204, 204 };
/// Fraction of its own color the covered glyph keeps. A terminal cell cannot
/// alpha-composite the browser's selection layer over the text, so the glyph is
/// blended toward the selection background instead.
const selection_text_alpha: f32 = 0.7;

/// Diff editor backgrounds. Upstream `diffEditor.insertedLineBackground`
/// (rgba(155,185,85,.2)), `removedLineBackground` (rgba(255,0,0,.2)),
/// `insertedTextBackground` (#9ccc2c33) and `removedTextBackground` (#ff000033)
/// are translucent; cells have no alpha, so these are composited over the dark
/// editor background.
const diff_insert_line_background = [3]u8{ 55, 61, 41 };
const diff_delete_line_background = [3]u8{ 75, 24, 24 };
const diff_filler_background = [3]u8{ 40, 42, 44 };
const diff_insert_char_background = [3]u8{ 74, 84, 45 };
const diff_delete_char_background = [3]u8{ 92, 30, 30 };

/// Overview-ruler marker colors. Cells have no alpha, so the translucent
/// upstream theme colors are composited over the dark editor background.
/// Find/current-find follow `editorOverviewRuler.findMatchForeground`; the
/// current match keeps the stronger inline find color so it stands out.
const overview_find_color = terminal_decorations.overview_find_color;
const overview_bracket_color = terminal_decorations.overview_bracket_color;
const overview_word_color = terminal_decorations.overview_word_color;
const overview_cursor_color = [3]u8{ 92, 93, 91 };
const overview_secondary_cursor_color = [3]u8{ 86, 70, 26 };
/// The thumb is intentionally a little brighter than the markers so it remains
/// distinguishable while the marker cells stay subdued.
const scrollbar_thumb_color = [3]u8{ 108, 108, 108 };

/// Key for the view's shared paint styles: token color + attributes, the
/// inline-decoration class list and the terminal cell flags. This is the
/// terminal equivalent of the browser's CSS class list on a text span.
const PaintStyleKey = struct {
    foreground: u9,
    attrs: u8,
    flags: u32,
    is_whitespace: bool,
    focused: bool,
    class: []const u8,

    const Context = struct {
        pub fn hash(_: Context, key: PaintStyleKey) u64 {
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(std.mem.asBytes(&key.foreground));
            hasher.update(std.mem.asBytes(&key.attrs));
            hasher.update(std.mem.asBytes(&key.flags));
            hasher.update(std.mem.asBytes(&key.is_whitespace));
            hasher.update(std.mem.asBytes(&key.focused));
            hasher.update(key.class);
            return hasher.final();
        }

        pub fn eql(_: Context, a: PaintStyleKey, b: PaintStyleKey) bool {
            return a.foreground == b.foreground and
                a.attrs == b.attrs and
                a.flags == b.flags and
                a.is_whitespace == b.is_whitespace and
                a.focused == b.focused and
                std.mem.eql(u8, a.class, b.class);
        }
    };
};

const default_paint_style: ui.style.PaintStyle = .{};

pub const PerfCounters = struct {
    full_box_solves: usize = 0,
    /// Incremental sync passes after the first full solve.
    incremental_syncs: usize = 0,
    /// Incremental passes where a retained chrome part issued explicit box
    /// operations. The whole-chrome subtree rebuild no longer runs per frame.
    chrome_rebuilds: usize = 0,
    chrome_subtrees_added: usize = 0,
    chrome_subtrees_rebuilt: usize = 0,
    chrome_subtrees_translated: usize = 0,
    chrome_subtrees_removed: usize = 0,
    line_added: usize = 0,
    line_rebuilt: usize = 0,
    line_translated: usize = 0,
};

pub const View = struct {
    const Mount = struct {
        surface: *ui.Window,
        parent: *ui.Node,
        x: usize,
        y: usize,
        left: usize,
    };

    handle: editor_view.IEditorView = undefined,
    allocator: std.mem.Allocator,
    editor: *Editor,
    surface: ui.Window,
    owns_surface: bool = false,
    requires_mount: bool = false,
    pointer_shapes: bool = false,
    mount: ?Mount = null,
    viewport_width: usize = 0,
    viewport_height: usize = 0,

    /// Overlay widgets anchored to an editor corner, painted above the lines
    /// and the status row.
    /// Content widgets anchored to model positions, painted above the lines
    /// and below the overlays (the hover widget is one).
    /// Content widget containers for the current frame, used to hit-test and
    /// to keep pointer events out of the text.
    /// Overlay widget rectangles for the current frame; pointer events on an
    /// overlay must not reach the editor's hover logic.
    /// Primary-cursor row relative to the viewport, when it is on screen.
    cursor_row: ?usize = null,
    /// Absolute terminal column of the primary caret.
    cursor_col: usize = 0,
    /// Presentation of the primary caret for the terminal hardware cursor.
    cursor_shape: ui.screen.CursorShape = .block,
    cursor_blinking: bool = true,
    cursor_visible: bool = true,
    /// Width of the rightmost cells reserved for the combined overview ruler
    /// and scrollbar. The editor wraps around the same width.
    scrollbar_width: usize = 0,
    /// Terminal find view zone: blank rows reserved above line 1. The find
    /// widget paints over these rows; text and hit testing start below them.
    top_inset_rows: usize = 0,
    mouse_handler: TerminalMouseHandler = .{},
    /// Workbench status-bar text supplied through the ported
    /// `StatusbarModel`. Empty slices fall back to the editor's own status
    /// string so standalone editor view tests keep their old contract.
    status_left: [512]u8 = undefined,
    status_left_len: usize = 0,
    status_right: [256]u8 = undefined,
    status_right_len: usize = 0,
    /// Whether this view paints the editor's fallback status row. The
    /// multi-group workbench disables it in favour of its status-bar part.
    status_bar_visible: bool = true,
    ghost_text: @import("../vs/editor/contrib/inlineCompletions/browser/ghostText.zig").GhostText,
    sticky_host_storage: @import("../vs/editor/contrib/stickyScroll/browser/stickyScrollHost.zig").StickyScrollHost = undefined,
    /// The retained editor subtree (viewport, windowed content, chrome).
    /// Ordinary refreshes update these nodes in place.
    document_ready: bool = false,
    /// A pane can request focus before its editor subtree has been mounted.
    pending_text_focus: bool = false,
    root_node: ?*ui.Node = null,
    content_root: ?*ui.Node = null,
    /// Horizontal viewport for the rendered line content. The UI library owns
    /// the clip/translate nodes; the editor mirrors ViewLayout's scroll offset
    /// into it each frame. Vertical scrolling stays the view-model line window.
    line_scroll: ui.ScrollView = undefined,
    line_scroll_ready: bool = false,
    line_scroll_applied: usize = 0,
    line_scroll_width: usize = 0,
    line_scroll_text_width: usize = 0,
    line_scroll_text_height: usize = 0,
    /// Content layer for ported block decorations. It sits before the line
    /// nodes in `content_root`, so block backgrounds/borders paint under text.
    block_root: ?*ui.Node = null,
    block_nodes: std.array_list.Managed(*ui.Node),
    chrome_root: ?*ui.Node = null,
    /// Stable containers for the retained chrome parts, in paint order. Each
    /// part updates its own container; a refresh never clears the chrome root.
    gutter_root: ?*ui.Node = null,
    zone_content_root: ?*ui.Node = null,
    zone_margin_root: ?*ui.Node = null,
    scrollbar_root: ?*ui.Node = null,
    overlay_widgets_root: ?*ui.Node = null,
    content_widgets_root: ?*ui.Node = null,
    /// Editor-dom overflow hosts (upstream `overflowingContentWidgetsDomNode`
    /// and `overflowingOverlayWidgetsDomNode`), painted above the guard.
    overflowing_content_widgets_root: ?*ui.Node = null,
    overflowing_overlay_widgets_root: ?*ui.Node = null,
    status_root: ?*ui.Node = null,
    /// The retained status row updates its text when the signature changes.
    status_bar: ?*ui.Node = null,
    status_left_text: ?*ui.Node = null,
    status_right_box: ?*ui.Node = null,
    status_right_text: ?*ui.Node = null,
    status_signature: u64 = 0,
    status_active: bool = false,
    status_row: usize = 0,
    /// The box tree has to be rebuilt from scratch (first frame, resize,
    /// theme rescan or the incremental capacity bound).
    needs_full_box_rebuild: bool = true,
    /// Retained-path work counters; the benchmark prints these so a chrome
    /// retainer can be measured against the line path instead of guessed.
    perf: PerfCounters = .{},
    /// Diagnostic counter for tests/benchmarks: immediate render passes.
    render_count: usize = 0,
    last_bracket_generation: ?usize = null,
    /// Contribution callbacks notified after `editor.*` view settings change.
    configuration_listeners: std.ArrayList(ConfigurationListener),
    tab_focus: ?*@import("../vs/editor/browser/config/tabFocus.zig").TabFocus = null,
    tab_focus_listener: ?usize = null,
    /// Bridges the terminal editor to the ported `ViewLines` stack. The
    /// renderer below consumes its rendered line records.
    terminal_view_host: *TerminalViewHost,
    /// Active color-theme palette; null keeps the standalone fallback colors.
    theme_colors: ?*const theme_colors_mod.ThemeColors = null,
    /// Host services for the sticky-scroll context menu.
    sticky_menu_service: ?@import("../vs/platform/contextview/browser/contextMenuService.zig").IContextMenuService = null,
    sticky_commands: ?@import("../vs/editor/common/languages.zig").CommandHost = null,
    sticky_definition_context: ?*anyopaque = null,
    sticky_definition: ?*const fn (context: *anyopaque, position: @import("../vs/editor/common/core/position.zig").Position) void = null,
    sticky_has_definition: ?*const fn (context: *anyopaque, position: @import("../vs/editor/common/core/position.zig").Position) bool = null,
    aria_label: ?[]u8 = null,
    /// Interned paint styles for visible text runs, keyed by the CSS-class
    /// analogue. Cleared when the theme changes.
    paint_styles: std.HashMapUnmanaged(PaintStyleKey, *const ui.style.PaintStyle, PaintStyleKey.Context, 80) = .empty,
    /// Non-transparent bracket-highlight colors, in theme order, cycled by
    /// `bracket-highlighting-N`. Refreshed when the palette changes.
    bracket_highlight_colors: [6]ui.Color = undefined,
    bracket_highlight_color_count: usize = 0,
    /// The same pool before transparent entries are dropped. Guide colors are
    /// derived from the color at the *same* level, like upstream, not from the
    /// cycled colorization pool.
    bracket_highlight_by_level: [6]?ui.Color = undefined,
    bracket_guide_colors: [6]GuideColors = undefined,
    bracket_guide_color_count: usize = 0,
    indent_guide_colors: [6]GuideColors = undefined,
    indent_guide_color_count: usize = 0,
    unexpected_bracket_color: ui.Color = .{ .r = 210, .g = 20, .b = 21 },

    pub fn init(allocator: std.mem.Allocator, editor: *Editor) !*View {
        const self = try allocator.create(View);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .ghost_text = .{ .editor = editor },
            .surface = undefined,
            .block_nodes = std.array_list.Managed(*ui.Node).init(allocator),
            .configuration_listeners = .empty,
            .terminal_view_host = undefined,
        };
        self.refreshBracketHighlightColors();
        self.terminal_view_host = try TerminalViewHost.init(allocator, editor);
        errdefer self.terminal_view_host.deinit();
        self.ghost_text.zones = &self.terminal_view_host.viewRef().view_zones;
        try self.terminal_view_host.viewRef().addContentWidget(self.ghost_text.widget());

        editor.setScrollbarWidth(overviewRulerWidth(editor));
        self.scrollbar_width = editor.scrollbar_width;
        // The first paint/render flushes the initial render. Callers that only
        // construct a view (the workbench open path) can batch widget and
        // layout changes before paying for it.
        return self;
    }

    pub fn createHandle(allocator: std.mem.Allocator, editor: *Editor) !*editor_view.IEditorView {
        const self = try init(allocator, editor);
        self.handle = editor_view.IEditorView.bind(self);
        return &self.handle;
    }

    pub fn createWorkbenchHandle(allocator: std.mem.Allocator, editor: *Editor) !*editor_view.IEditorView {
        const handle = try createHandle(allocator, editor);
        nativeView(handle).requires_mount = true;
        return handle;
    }

    /// Only the terminal host and its renderer tests inspect native state.
    pub fn nativeView(handle: *editor_view.IEditorView) *View {
        return @ptrCast(@alignCast(handle.context));
    }

    pub fn deinit(self: *View) void {
        if (self.tab_focus) |mode| if (self.tab_focus_listener) |id| mode.on_did_change_tab_focus.unlisten(id);
        self.ghost_text.clear();
        self.block_nodes.deinit();
        self.clearPaintStyles();
        self.paint_styles.deinit(self.allocator);
        self.configuration_listeners.deinit(self.allocator);
        if (self.aria_label) |label| self.allocator.free(label);
        _ = self.terminal_view_host.viewRef().removeContentWidget("glyph-tooltip");
        self.terminal_view_host.deinit();
        if (self.mount != null) {
            if (self.root_node) |root| {
                root.remove();
                root.release();
            }
        } else if (self.owns_surface) {
            self.surface.deinit();
        }
        self.allocator.destroy(self);
    }

    fn renderSurface(self: *View) *ui.Window {
        return if (self.mount) |mount| mount.surface else &self.surface;
    }

    fn ensureSurface(self: *View) !void {
        if (self.mount != null or self.owns_surface) return;
        if (self.requires_mount) return error.ViewNotMounted;
        self.surface = try ui.Window.init(self.allocator, .{
            .cols = self.editor.screen_width,
            .rows = self.editor.screen_height,
            .tab_size = self.editor.tabSize(),
            .measure_width = cellMetrics.measureCodepoint,
            .pointer_shapes = self.pointer_shapes,
        });
        errdefer self.surface.deinit();
        try editor_css.register(self.surface.document());
        try editor_contrib_css.register(self.surface.document());
        try editor_contrib_css.hover.registerTheme(self.surface.document(), theme_colors_mod.ThemeColors.hoverTheme(self.theme_colors));
        try editor_contrib_css.parameter_hints.registerTheme(self.surface.document(), editor_contrib_css.parameter_hints.resolveTheme(self.themeColors()));
        try editor_contrib_css.rename.registerTheme(self.surface.document(), editor_contrib_css.rename.resolveTheme(self.themeColors()));
        try editor_contrib_css.light_bulb.registerTheme(self.surface.document(), editor_contrib_css.light_bulb.resolveTheme(self.themeColors()));
        try editor_contrib_css.message.registerTheme(self.surface.document(), editor_contrib_css.message.resolveTheme(self.themeColors()));
        self.owns_surface = true;
    }

    /// Attaches the editor element to a workbench editor instance. Moving the
    /// tab reparents the same element in the shared document.
    pub fn mountInto(self: *View, parent: *ui.Node, x: usize, y: usize, left: usize) !void {
        const surface = parent.document.defaultView() orelse return error.MissingWindow;
        if (self.mount) |previous| {
            std.debug.assert(previous.surface == surface);
            if (self.root_node) |root| {
                if (root.parent != parent) _ = try parent.appendChild(root);
                if (previous.left != left) {
                    var style = root.style().*;
                    style.left = .{ .cells = @floatFromInt(left) };
                    try root.setStyle(style);
                }
            }
        } else if (self.owns_surface) {
            self.terminal_view_host.viewRef().view_zones.prepareNodeReset();
            self.terminal_view_host.viewRef().view_zones.releaseRetiredNodes(null);
            self.terminal_view_host.viewRef().getViewLines().flushWindow();
            self.terminal_view_host.viewRef().contentWidgets().prepareNodeReset();
            self.terminal_view_host.viewRef().overlayWidgets().prepareNodeReset(true);
            self.pending_text_focus = self.pending_text_focus or self.isFocused();
            self.surface.deinit();
            self.owns_surface = false;
            self.root_node = null;
            self.block_root = null;
            self.content_root = null;
            self.block_nodes.clearRetainingCapacity();
            self.line_scroll_ready = false;
            self.resetChromeRoots();
            self.document_ready = false;
            self.invalidate();
        }
        self.mount = .{ .surface = surface, .parent = parent, .x = x, .y = y, .left = left };
        if (self.pending_text_focus) self.focusEditor();
    }

    /// Detaches a mounted editor that no longer occupies a visible instance.
    pub fn detach(self: *View) void {
        if (self.mount == null) return;
        const root = self.root_node orelse return;
        _ = self.setFocused(false);
        root.remove();
    }

    /// A containing ViewZone is being removed or its document replaced. An
    /// embedded control keeps its text model and viewport state, but releases
    /// every pointer into the old native document before that document dies.
    pub fn unmountSurface(self: *View) void {
        if (self.mount == null) return;
        _ = self.setFocused(false);
        self.terminal_view_host.viewRef().view_zones.prepareNodeReset();
        self.terminal_view_host.viewRef().view_zones.releaseRetiredNodes(null);
        self.terminal_view_host.viewRef().getViewLines().flushWindow();
        self.terminal_view_host.viewRef().contentWidgets().prepareNodeReset();
        self.terminal_view_host.viewRef().overlayWidgets().prepareNodeReset(true);
        if (self.root_node) |root| {
            root.remove();
            root.release();
        }
        self.mount = null;
        self.root_node = null;
        self.block_root = null;
        self.content_root = null;
        self.block_nodes.clearRetainingCapacity();
        self.line_scroll_ready = false;
        self.resetChromeRoots();
        self.document_ready = false;
        self.needs_full_box_rebuild = true;
        self.invalidate();
    }

    pub fn surfaceContext(self: *View) @import("../vs/editor/browser/widget/codeEditor/terminalEditorView.zig").SurfaceContext {
        return .{ .surface = self.renderSurface(), .x = if (self.mount) |mounted| mounted.x else 0, .y = if (self.mount) |mounted| mounted.y else 0 };
    }

    pub fn isMounted(self: *const View) bool {
        return self.mount != null;
    }

    fn focusedElement(self: *View) ?*ui.Node {
        if (self.mount == null and !self.owns_surface) return null;
        const focus = self.renderSurface().document().focusedElement() orelse return null;
        return if (self.ownsNode(focus)) focus else null;
    }

    fn ownsNode(self: *const View, target: *ui.Node) bool {
        var current: ?*ui.Node = target;
        while (current) |node| : (current = node.parent) {
            if (node == self.root_node) return true;
        }
        return false;
    }

    fn elementAt(self: *View, x: usize, y: usize) !?*ui.Node {
        const surface = self.renderSurface();
        const origin_x = if (self.mount) |mount| mount.x else 0;
        const origin_y = if (self.mount) |mount| mount.y else 0;
        const surface_x = origin_x + x;
        const surface_y = origin_y + y;
        const hit = try surface.elementFromPoint(surface_x, surface_y);
        if (hit) |node| if (self.ownsNode(node)) {
            if (self.nodeWithin(node, self.chrome_root)) return node;
            if (self.zoneAt(surface_x, surface_y)) |zone_node| return zone_node;
            return node;
        };
        // The zone layer can paint below `view-lines`, where the ordinary hit
        // test returns the line container or nothing at all.
        return self.zoneAt(surface_x, surface_y);
    }

    fn nodeWithin(_: *View, node: *ui.Node, ancestor: ?*ui.Node) bool {
        const root = ancestor orelse return false;
        var current: ?*ui.Node = node;
        while (current) |value| : (current = value.parent) {
            if (value == root) return true;
        }
        return false;
    }

    /// Deepest painted node in the zone layer under a surface coordinate.
    /// Uses the solved box tree because DOM nodes do not carry geometry.
    fn zoneAt(self: *View, x: usize, y: usize) ?*ui.Node {
        const root = self.zone_content_root orelse return null;
        const tree = self.renderSurface().box_tree;
        const box = tree.find(root) orelse return null;
        return zoneBoxAt(box, @floatFromInt(x), @floatFromInt(y), false);
    }

    fn zoneBoxAt(box: *const ui.LayoutBox, x: f64, y: f64, allow_self: bool) ?*ui.Node {
        if (box.kind == .element and box.style.display == .none) return null;
        if (box.kind == .text) return if (rectHasPoint(box.rect, x, y)) box.owner else null;
        const inside = rectHasPoint(box.rect, x, y);
        var index = box.children.items.len;
        while (index > 0) {
            index -= 1;
            const child = box.children.items[index];
            if (rectHasPoint(child.rect, x, y)) {
                if (zoneBoxAt(child, x, y, true)) |hit| return hit;
            }
        }
        return if (allow_self and inside) box.owner else null;
    }

    fn rectHasPoint(rect: ui.Rect, x: f64, y: f64) bool {
        return rect.floatW() > 0 and rect.floatH() > 0 and
            x >= rect.floatX() and x < rect.floatX() + rect.floatW() and
            y >= rect.floatY() and y < rect.floatY() + rect.floatH();
    }

    // UI listeners use document coordinates, while the editor mouse target
    // factory uses viewport-relative cells.
    fn dispatchAt(self: *View, target: *ui.Node, event: *ui.MouseEvent) void {
        const x = event.x;
        const y = event.y;
        if (self.mount) |mount| {
            event.x += mount.x;
            event.y += mount.y;
        }
        self.renderSurface().document().dispatchMouse(target, event);
        event.x = x;
        event.y = y;
    }

    /// Registers a contribution callback invoked after view settings change.
    pub fn addConfigurationListener(self: *View, listener: ConfigurationListener) !void {
        try self.configuration_listeners.append(self.allocator, listener);
    }

    pub fn removeConfigurationListener(self: *View, listener: ConfigurationListener) void {
        for (self.configuration_listeners.items, 0..) |existing, index| {
            if (existing.context == listener.context and existing.notify == listener.notify) {
                _ = self.configuration_listeners.orderedRemove(index);
                return;
            }
        }
    }

    /// Marks the current document stale. The next paint/render flushes it.
    pub fn invalidate(self: *View) void {
        self.terminal_view_host.viewRef().forceRender();
    }

    pub fn setTopInset(self: *View, rows: usize) void {
        const max_rows = self.editor.screen_height -| 1;
        const clamped = @min(rows, max_rows);
        self.editor.setTopInset(clamped);
        if (clamped == self.top_inset_rows) return;
        self.top_inset_rows = clamped;
        self.applyTopInset();
        self.needs_full_box_rebuild = true;
        self.invalidate();
    }

    fn applyTopInset(self: *View) void {
        const rows = self.editor.screen_height;
        const inset = self.top_inset_rows;
        const height = @max(rows -| inset, 1);
        const inset_f: f64 = @floatFromInt(inset);
        const height_f: f64 = @floatFromInt(height);
        const roots = [_]?*ui.Node{
            self.block_root,
            self.content_root,
            self.gutter_root,
            self.scrollbar_root,
            self.content_widgets_root,
            self.overlay_widgets_root,
        };
        for (roots) |maybe_node| {
            const node = maybe_node orelse continue;
            node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatCast(inset_f) },
                .width = .{ .percent = 100 },
                .height = .{ .cells = @floatCast(height_f) },
            }) catch {};
        }
        const zone_roots = [_]?*ui.Node{ self.zone_content_root, self.zone_margin_root };
        for (zone_roots) |maybe_node| {
            const node = maybe_node orelse continue;
            node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = @floatCast(inset_f) },
                .width = .{ .percent = 100 },
                .height = .{ .cells = @floatFromInt(self.editor.textHeight()) },
                .overflow = .hidden,
            }) catch {};
        }
    }

    pub fn needsRender(self: *const View) bool {
        return self.terminal_view_host.viewConst().shouldRender();
    }

    /// Diagnostic counter for tests/benchmarks: immediate render passes.
    pub fn renderCount(self: *const View) usize {
        return self.render_count;
    }

    pub fn perfCounters(self: *const View) PerfCounters {
        return self.perf;
    }

    fn ensureRendered(self: *View) !void {
        try self.render(true, false);
    }

    pub fn viewZones(self: *View) *@import("../vs/editor/browser/viewParts/viewZones/viewZones.zig").ViewZones {
        return &self.terminal_view_host.viewRef().view_zones;
    }

    /// Registers an overlay widget. The caller owns the widget struct and must
    /// keep its context alive until it is removed or the view is destroyed.
    pub fn addOverlayWidget(self: *View, widget: editorBrowser.IOverlayWidget) !void {
        try self.terminal_view_host.viewRef().addOverlayWidget(widget);
        self.invalidate();
    }

    /// Registers a content widget anchored to a model position.
    pub fn addContentWidget(self: *View, widget: editorBrowser.IContentWidget) !void {
        try self.terminal_view_host.viewRef().addContentWidget(widget);
        self.invalidate();
    }

    /// Enables or disables the view's own status row. Disabling it gives the
    /// surface's last row back to editor text.
    /// Changes the cell columns reserved for the overview ruler/scrollbar.
    /// The read-only preview uses zero; the multi-pane workbench keeps the
    /// default computed width.
    pub fn setScrollbarWidth(self: *View, width: usize) !void {
        if (self.scrollbar_width == width) return;
        self.scrollbar_width = width;
        self.editor.setScrollbarWidth(width);
        self.document_ready = false;
        try self.refresh();
    }

    pub fn setStatusBarVisible(self: *View, visible: bool) !void {
        if (self.status_bar_visible == visible) return;
        self.status_bar_visible = visible;
        self.editor.setStatusRow(visible);
        self.document_ready = false;
        self.invalidate();
    }

    /// Supplies the standalone editor view's fallback status text. Workbench
    /// tabs disable this row and use the workbench status bar instead.
    pub fn setStatusText(self: *View, left: []const u8, right: []const u8) void {
        const left_len = @min(left.len, self.status_left.len);
        @memcpy(self.status_left[0..left_len], left[0..left_len]);
        self.status_left_len = left_len;
        const right_len = @min(right.len, self.status_right.len);
        @memcpy(self.status_right[0..right_len], right[0..right_len]);
        self.status_right_len = right_len;
    }

    /// Replaces the find contribution's model decorations.
    pub fn setDecorations(self: *View, decorations: []const editorBrowser.Decoration) !void {
        try self.replaceModelDecorations(DecorationOwner.find, decorations);
    }

    /// Sets (or clears, with an empty slice) the hover highlight range.
    pub fn setHoverDecorations(self: *View, decorations: []const editorBrowser.Decoration) !void {
        try self.replaceModelDecorations(DecorationOwner.hover, decorations);
    }

    /// Sets (or clears, with an empty slice) the word-occurrence highlights.
    pub fn setWordHighlights(self: *View, decorations: []const editorBrowser.Decoration) !void {
        try self.replaceModelDecorations(DecorationOwner.word, decorations);
    }

    /// Sets the range highlighted by the Search view.
    pub fn setSearchHighlights(self: *View, decorations: []const editorBrowser.Decoration) !void {
        try self.replaceModelDecorations(DecorationOwner.search, decorations);
    }

    /// Sets (or clears) the Problems marker-selection range. This is the
    /// terminal `rangeHighlight` decoration and uses its own owner so Search
    /// highlights are not cleared by Problems.
    pub fn setMarkerSelectionHighlights(self: *View, decorations: []const editorBrowser.Decoration) !void {
        try self.replaceModelDecorations(DecorationOwner.marker_selection, decorations);
    }

    pub fn clearDecorations(self: *View) !void {
        try self.setDecorations(&.{});
    }

    fn replaceModelDecorations(
        self: *View,
        owner: usize,
        decorations: []const editorBrowser.Decoration,
    ) !void {
        try terminal_decorations.replaceModelDecorationsFor(self.editor.model, owner, decorations);
    }

    pub const ModelDecorationSink = terminal_decorations.ModelDecorationSink;

    pub fn removeOverlayWidget(self: *View, id: []const u8) !void {
        if (self.terminal_view_host.viewRef().removeOverlayWidget(id)) {
            self.invalidate();
        }
    }

    pub fn removeContentWidget(self: *View, id: []const u8) !void {
        if (self.terminal_view_host.viewRef().removeContentWidget(id)) {
            self.invalidate();
        }
    }

    pub fn interface(self: *View) editorBrowser.IEditorKeyTarget {
        return .{ .context = self, .dispatch_fn = struct {
            fn dispatch(context: *anyopaque, event: *ui.KeyEvent) bool {
                const view: *View = @ptrCast(@alignCast(context));
                return view.dispatchKey(event);
            }
        }.dispatch, .copy_text_selection = struct {
            fn copy(context: *anyopaque, event: *ui.KeyEvent) bool {
                const view: *View = @ptrCast(@alignCast(context));
                return view.dispatchSelectionCopy(event);
            }
        }.copy };
    }

    fn selectionClipboard(accessor: @import("../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor) ?ui.text_selection.Clipboard {
        const clipboard = accessor.get(@import("../vs/platform/clipboard/common/clipboardService.zig").clipboard_service_id) catch return null;
        return .{ .context = clipboard.context, .write = clipboard.write_text };
    }

    fn dispatchSelectionCopy(self: *View, event: *ui.KeyEvent) bool {
        if (!ui.text_selection.isCopyKey(event)) return false;
        self.ensureRendered() catch return false;
        const services = self.editor.contribution_services orelse return false;
        const clipboard = (services.invokeFunction(selectionClipboard, .{}) catch return false) orelse return false;
        const doc = self.renderSurface().document();
        const scope = doc.text_selection.scope orelse return false;
        if (!self.ownsNode(scope)) return false;
        return doc.text_selection.handleKey(doc, event, clipboard);
    }

    /// Sends the event through the widget document when a widget owns focus.
    /// Returns true when a listener consumed it, so the editor must not also
    /// handle the key.
    pub fn dispatchKey(self: *View, event: *ui.KeyEvent) bool {
        if (self.dispatchSelectionCopy(event)) return true;
        self.ensureRendered() catch return false;
        if (self.editor.on_did_key_down.hasListeners()) {
            self.editor.on_did_key_down.fire(event) catch {};
            if (event.default_prevented or event.propagation_stopped) return true;
        }
        const target = self.focusedElement() orelse return false;
        // In editing mode the editor keybinding handles Tab. Sequential focus
        // traversal goes through dispatchTabFocus when Tab Moves Focus is on.
        if (target == self.root_node and (event.key == .tab or event.key == .backtab)) return false;
        const doc = self.renderSurface().document();
        doc.dispatchEvent(event);
        return event.default_prevented or event.propagation_stopped;
    }

    /// The visible editor is the first tab stop. DOM
    /// widgets follow it, and the focus scope yields to the outer editor or
    /// workbench when the last stop is reached.
    pub fn dispatchTabFocus(self: *View, event: *ui.KeyEvent, direction: ui.dom.FocusDirection) bool {
        self.ensureRendered() catch return false;
        const root = self.root_node orelse return false;
        const doc = self.renderSurface().document();
        if (self.focusedElement() != null) {
            if (self.editor.on_did_key_down.hasListeners()) {
                self.editor.on_did_key_down.fire(event) catch {};
                if (event.default_prevented or event.propagation_stopped) return true;
            }
            return doc.dispatchEventInFocusScope(event, root);
        }
        return direction == .forward and doc.focusScopeEdge(root, .forward);
    }

    pub fn focusTabEdge(self: *View, direction: ui.dom.FocusDirection) void {
        self.ensureRendered() catch return;
        if (direction == .backward) if (self.root_node) |root| {
            if (self.renderSurface().document().focusScopeEdge(root, .backward)) return;
        };
        self.focusEditor();
    }

    /// Hit-tests and dispatches a mouse event, then applies the editor's own
    /// default actions: a press places the caret, a drag selects, and the wheel
    /// scrolls the viewport. Returns true when the caret or selection changed.
    pub fn dispatchMouse(self: *View, event: *ui.MouseEvent) !bool {
        try self.ensureRendered();
        if (event.kind != .wheel) {
            const horizontal_hovered = self.isHorizontalScrollbarHit(event.x, event.y);
            const scrollbar = self.terminal_view_host.viewRef().scrollbarPart();
            if (scrollbar.setHorizontalHovered(horizontal_hovered)) self.invalidate();
            if (scrollbar.setHovered(!horizontal_hovered and mouseIsScrollbarHit(self, event.x, event.y))) self.invalidate();
        }
        const mouse_target_data = try self.mouseTargetAt(event.x, event.y);
        if (self.editor.on_did_mouse_event.hasListeners()) {
            try self.editor.on_did_mouse_event.fire(.{ .target = mouse_target_data, .event = event });
            if (event.default_prevented or event.propagation_stopped) return true;
        }
        const glyph_line = if (event.y >= self.top_inset_rows and event.x < self.editor.gutterGlyphWidth()) self.editor.viewLineAtViewportRow(event.y - self.top_inset_rows) else null;
        if (try self.terminal_view_host.dispatchGlyphMarginMouse(glyph_line, event.x, event)) return true;
        const surface = self.renderSurface();
        const hit = if (event.kind == .move) hit: {
            const mount_x = if (self.mount) |mount| mount.x else 0;
            const mount_y = if (self.mount) |mount| mount.y else 0;
            _ = try surface.updateHoverAt(event.x + mount_x, event.y + mount_y);
            const node = surface.document().hoverTarget() orelse break :hit null;
            if (self.ownsNode(node) and !self.nodeWithin(node, self.chrome_root)) {
                if (self.zoneAt(event.x + mount_x, event.y + mount_y)) |zone_node| break :hit zone_node;
            }
            break :hit if (self.ownsNode(node)) node else null;
        } else try self.elementAt(event.x, event.y);
        const target = hit orelse (self.root_node orelse return false);
        self.dispatchAt(target, event);
        if (event.kind == .down and event.y >= self.top_inset_rows and event.x < self.editor.textAreaRight() and !self.pointInWidget(event.x, event.y)) {
            const row = event.y - self.top_inset_rows;
            if (row < self.editor.textHeight()) {
                if (try self.editor.viewLayout().getWhitespaceAtVerticalOffset(@floatFromInt(self.editor.scrollTop() + row))) |zone| {
                    if (self.terminal_view_host.viewRef().view_zones.shouldSuppressMouseDownOnViewZone(zone.id)) return event.default_prevented;
                }
            }
        }
        if (event.kind == .wheel) return false;
        return self.mouse_handler.dispatch(.{
            .context = self,
            .element_from_point = mouseElementAt,
            .root_node = mouseRootNode,
            .is_scrollbar_hit = mouseIsScrollbarHit,
            .begin_scrollbar_drag = mouseBeginScrollbarDrag,
            .end_scrollbar_drag = mouseEndScrollbarDrag,
            .scrollbar_dragging = mouseScrollbarDragging,
            .drag_scrollbar = mouseDragScrollbar,
            .toggle_fold = mouseToggleFold,
            .dispatch_navigation = mouseDispatchNavigation,
            .select_on_line_numbers = mouseSelectOnLineNumbers,
            .now_ms = mouseNowMs,
            .dispatch_click = mouseDispatchClick,
        }, event, mouse_target_data);
    }

    fn onWheel(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *View = @ptrCast(@alignCast(context orelse return));
        if (event.default_prevented or (event.delta_x == 0 and event.delta_y == 0)) return;
        const top = (if (self.mount) |mount| mount.y else 0) + self.top_inset_rows;
        // The editor scrollbar and gutter are inside the scrollable element;
        // the native header and status row are not.
        if (event.y < top or event.y - top >= self.editor.scrollableAreaHeight()) return;
        const host = self.terminal_view_host;
        const scrollbar_options = host.options.get(.scrollbar);
        if (!scrollbar_options.handle_mouse_wheel) return;
        const changed = host.viewRef().scrollbarPart().delegateScrollFromMouseWheelEvent(
            self.editor.viewLayout(),
            event.delta_x,
            event.delta_y,
            event.mods,
            host.options.get(.mouseWheelScrollSensitivity),
            host.options.get(.fastScrollSensitivity),
            host.options.get(.scrollPredominantAxis),
        );
        if (changed or scrollbar_options.always_consume_mouse_wheel) {
            event.preventDefault();
            event.stopPropagation();
        }
    }

    fn mouseIsScrollbarHit(context: *anyopaque, x: usize, y: usize) bool {
        const self: *View = @ptrCast(@alignCast(context));
        return !self.pointInWidget(x, y) and (self.isHorizontalScrollbarHit(x, y) or
            (self.isScrollbarCell(x) and y >= self.top_inset_rows and y - self.top_inset_rows < self.editor.textHeight()));
    }

    fn mouseBeginScrollbarDrag(context: *anyopaque, x: usize, y: usize) void {
        const self: *View = @ptrCast(@alignCast(context));
        const scrollbar = self.terminal_view_host.viewRef().scrollbarPart();
        if (self.isHorizontalScrollbarHit(x, y)) {
            scrollbar.beginHorizontalDrag(self.editor.viewLayout(), x - self.editor.gutterWidth(), self.terminal_view_host.options.get(.scrollbar).scroll_by_page);
            self.invalidate();
            return;
        }
        scrollbar.endDrag();
        scrollbar.beginDrag(
            self.editor.viewLayout(),
            x,
            y -| self.top_inset_rows,
            self.editor.screen_width,
            self.scrollbar_width,
            self.editor.textHeight(),
        );
    }

    fn mouseEndScrollbarDrag(context: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(context));
        const scrollbar = self.terminal_view_host.viewRef().scrollbarPart();
        if (scrollbar.isDragging()) self.invalidate();
        scrollbar.endDrag();
    }

    fn mouseScrollbarDragging(context: *anyopaque) bool {
        const self: *View = @ptrCast(@alignCast(context));
        return self.terminal_view_host.viewRef().scrollbarPart().isDragging();
    }

    fn mouseDragScrollbar(context: *anyopaque, x: usize, y: usize) void {
        const self: *View = @ptrCast(@alignCast(context));
        const scrollbar = self.terminal_view_host.viewRef().scrollbarPart();
        if (scrollbar.horizontal.drag != null) {
            scrollbar.dragHorizontalTo(self.editor.viewLayout(), x -| self.editor.gutterWidth());
            return;
        }
        _ = scrollbar.dragTo(
            self.editor.viewLayout(),
            y -| self.top_inset_rows,
            self.editor.textHeight(),
        );
    }

    fn mouseToggleFold(context: *anyopaque, x: usize, y: usize) !bool {
        const self: *View = @ptrCast(@alignCast(context));
        return self.toggleFoldControl(x, y);
    }

    fn mouseDispatchNavigation(context: *anyopaque, data: @import("../vs/editor/browser/view/viewController.zig").IMouseDispatchData) void {
        const self: *View = @ptrCast(@alignCast(context));
        const view_controller = @import("../vs/editor/browser/view/viewController.zig");
        var commands = @import("../vs/editor/browser/coreCommands.zig").NavigationCommands{
            .editor = self.editor,
            .reveal_type = data.revealType,
        };
        const controller = view_controller.ViewController.init(self.terminal_view_host.context.configuration, self.terminal_view_host.viewModelInterface(), self.editor.model, commands.interface());
        controller.dispatchMouse(data);
    }

    fn mouseSelectOnLineNumbers(context: *anyopaque) bool {
        const self: *View = @ptrCast(@alignCast(context));
        return self.terminal_view_host.options.get(.selectOnLineNumbers);
    }

    fn mouseNowMs(context: *anyopaque) i64 {
        const self: *View = @ptrCast(@alignCast(context));
        return @import("../vs/base/common/timeCompat.zig").milliTimestamp(self.editor.clockIo());
    }

    fn mouseDispatchClick(
        context: *anyopaque,
        press_x: usize,
        press_y: usize,
        x: usize,
        y: usize,
        mods: ui.Modifiers,
        detail: usize,
    ) void {
        const self: *View = @ptrCast(@alignCast(context));
        const target = self.elementAt(x, y) catch null;
        const target_node = target orelse self.root_node orelse return;
        const press_target = (self.elementAt(press_x, press_y) catch null) orelse
            (self.root_node orelse target_node);
        const click_target = ui.event.commonInclusiveAncestor(press_target, target_node) orelse press_target;
        var click = ui.MouseEvent{
            .kind = .click,
            .x = x,
            .y = y,
            .button = .left,
            .mods = mods,
            .detail = detail,
        };
        self.dispatchAt(click_target, &click);
    }

    fn isHorizontalScrollbarHit(self: *View, x: usize, y: usize) bool {
        return self.editor.horizontalScrollbarHeight() > 0 and
            y == self.top_inset_rows + self.editor.textHeight() and
            x >= self.editor.gutterWidth() and x < self.editor.textAreaRight() and !self.pointInWidget(x, y);
    }

    fn isScrollbarCell(self: *View, x: usize) bool {
        if (self.scrollbar_width == 0) return false;
        const cols = self.editor.screen_width;
        return x >= cols -| self.scrollbar_width;
    }

    fn pointInWidget(self: *const View, x: usize, y: usize) bool {
        for (self.terminal_view_host.viewRef().contentWidgets().entries.items) |entry| {
            if (y >= self.top_inset_rows and entry.contains(x, y - self.top_inset_rows)) return true;
        }
        for (self.terminal_view_host.viewRef().overlayWidgets().entries.items) |entry| {
            if (entry.contains(x, y)) return true;
        }
        return false;
    }

    fn lineViewLineAt(self: *const View, target: *ui.Node) ?usize {
        var node: ?*ui.Node = target;
        while (node) |current| : (node = current.parent) {
            if (self.terminal_view_host.viewLineNumberForNode(current)) |view_line| return view_line;
        }
        return null;
    }

    /// The mouse target for a cell, classified by the ported
    /// `MouseTargetFactory` subset.
    pub fn mouseTargetAt(self: *View, x: usize, y: usize) !editorBrowser.MouseTarget {
        try self.ensureRendered();
        return mouse_target.createMouseTarget(.{
            .context = self,
            .element_at = mouseElementAt,
            .content_widget_contains = mouseContentWidgetContains,
            .overlay_widget_contains = mouseOverlayWidgetContains,
            .geometry = mouseGeometry,
            .view_line_at_row = mouseViewLineAtRow,
            .whitespace_at_row = mouseWhitespaceAtRow,
            .end_position_at_view_line = mouseEndPositionAtViewLine,
            .end_view_position_at_view_line = mouseEndViewPositionAtViewLine,
            .line_text_width = mouseLineTextWidth,
            .position_at_view_point = mousePositionAtViewPoint,
            .view_position_at_point = mouseViewPositionAtPoint,
            .injected_text_at_view_point = mouseInjectedTextAtViewPoint,
            .glyph_lane_at = mouseGlyphLaneAt,
        }, x, y);
    }

    fn mouseElementAt(context: *anyopaque, x: usize, y: usize) ?*ui.Node {
        const self: *View = @ptrCast(@alignCast(context));
        return self.elementAt(x, y) catch null;
    }

    fn mouseRootNode(context: *anyopaque) ?*ui.Node {
        const self: *View = @ptrCast(@alignCast(context));
        return self.root_node;
    }

    fn mouseContentWidgetContains(context: *anyopaque, x: usize, y: usize) bool {
        const self: *View = @ptrCast(@alignCast(context));
        for (self.terminal_view_host.viewRef().contentWidgets().entries.items) |entry| {
            if (y >= self.top_inset_rows and entry.contains(x, y - self.top_inset_rows)) return true;
        }
        return false;
    }

    fn mouseOverlayWidgetContains(context: *anyopaque, x: usize, y: usize) bool {
        const self: *View = @ptrCast(@alignCast(context));
        for (self.terminal_view_host.viewRef().overlayWidgets().entries.items) |entry| {
            if (entry.contains(x, y)) return true;
        }
        return false;
    }

    fn mouseGeometry(context: *anyopaque) mouse_target.Geometry {
        const self: *View = @ptrCast(@alignCast(context));
        return .{
            .cols = self.editor.screen_width,
            .text_height = self.editor.textHeight(),
            .gutter_width = self.editor.gutterWidth(),
            .glyph_width = self.editor.gutterGlyphWidth(),
            .top_view_line = self.editor.topViewLine(),
            .scroll_top = self.editor.scrollTop(),
            .view_line_count = self.editor.viewLineCount(),
            .scrollbar_width = self.scrollbar_width,
            .horizontal_scrollbar_height = self.editor.horizontalScrollbarHeight(),
            .top_inset = self.top_inset_rows,
            .scroll_left = self.editor.scrollLeft(),
        };
    }

    fn mouseViewLineAtRow(context: *anyopaque, row: usize) ?usize {
        const self: *View = @ptrCast(@alignCast(context));
        return self.editor.viewLineAtViewportRow(row);
    }

    fn mouseWhitespaceAtRow(context: *anyopaque, row: usize) !?@import("../vs/editor/common/viewModel.zig").IViewWhitespaceViewportData {
        const self: *View = @ptrCast(@alignCast(context));
        return self.editor.viewLayout().getWhitespaceAtVerticalOffset(@floatFromInt(self.editor.scrollTop() + row));
    }

    fn mouseEndViewPositionAtViewLine(context: *anyopaque, line: usize) !Position {
        const self: *View = @ptrCast(@alignCast(context));
        const data = try self.editor.viewLineData(line);
        return Position.init(line, data.maxColumn);
    }

    fn mouseEndPositionAtViewLine(context: *anyopaque, line: usize) !Position {
        const self: *View = @ptrCast(@alignCast(context));
        const data = try self.editor.viewLineData(line);
        return Position.init(self.editor.modelLineNumber(line), self.editor.modelColumnOfViewPosition(line, data.maxColumn));
    }

    fn mouseLineTextWidth(context: *anyopaque, view_line: usize) ?usize {
        const self: *View = @ptrCast(@alignCast(context));
        return self.terminal_view_host.getLineWidth(view_line);
    }

    fn mouseViewPositionAtPoint(context: *anyopaque, view_line: usize, column: usize) !Position {
        const self: *View = @ptrCast(@alignCast(context));
        return self.editor.viewPositionAtViewPoint(view_line, column);
    }

    fn mousePositionAtViewPoint(context: *anyopaque, view_line: usize, column: usize) !Position {
        const self: *View = @ptrCast(@alignCast(context));
        return self.editor.positionAtViewPoint(view_line, column);
    }

    fn mouseInjectedTextAtViewPoint(context: *anyopaque, view_line: usize, column: usize) !?@import("../vs/editor/common/modelLineProjectionData.zig").InjectedText {
        const self: *View = @ptrCast(@alignCast(context));
        return self.editor.injectedTextAtViewPoint(view_line, column);
    }

    fn mouseGlyphLaneAt(context: *anyopaque, line: usize, column: usize) ?@import("../vs/editor/common/model.zig").GlyphMarginLane {
        const self: *View = @ptrCast(@alignCast(context));
        const lanes = self.terminal_view_host.glyph_lanes.getLanesAtLine(self.allocator, line) catch return null;
        defer self.allocator.free(lanes);
        if (column >= lanes.len) return null;
        return lanes[column];
    }

    /// The last gutter cell is the fold-control column. It only toggles when
    /// the view line is the first output line of a model line with a region.
    fn foldControlAt(self: *const View, x: usize, y: usize) ?usize {
        if (!self.editor.hasFoldControl() or x != self.editor.foldCellColumn()) return null;
        if (y < self.top_inset_rows) return null;
        const content_y = y - self.top_inset_rows;
        if (content_y >= self.editor.textHeight()) return null;
        const view_line = self.editor.viewLineAtViewportRow(content_y) orelse return null;
        if (self.editor.outputLineIndex(view_line) != 0) return null;
        return view_line;
    }

    fn toggleFoldControl(self: *View, x: usize, y: usize) !bool {
        const view_line = self.foldControlAt(x, y) orelse return false;
        const changed = try self.editor.toggleFoldAtViewLine(view_line);
        if (changed) self.invalidate();
        return changed;
    }

    fn positionAtCell(self: *const View, view_line: usize, x: usize) !Position {
        const gutter = self.editor.gutterWidth();
        const signed: isize = @as(isize, @intCast(x)) - @as(isize, @intCast(gutter)) +
            @as(isize, @intCast(self.editor.scrollLeft()));
        const offset: usize = if (signed <= 0) 0 else @intCast(signed);
        return self.editor.viewPositionAtViewPoint(view_line, offset);
    }

    /// Mirrors the editor's horizontal scroll range into the UI scroll view.
    /// Returns the whole-cell offset actually applied by the view.
    fn syncLineScroll(self: *View, gutter: usize, text_width: usize, text_height: usize) !usize {
        if (!self.line_scroll_ready) return 0;
        const scroll_width = @max(
            text_width,
            @as(usize, @intFromFloat(self.editor.viewLayout().getScrollWidth())),
        );
        const geometry_changed = text_width != self.line_scroll_text_width or
            text_height != self.line_scroll_text_height or
            scroll_width != self.line_scroll_width;
        self.line_scroll.setViewportRect(@floatFromInt(gutter), 0, text_width, text_height);
        self.line_scroll.setContentSize(scroll_width, text_height);
        const wanted: usize = @intFromFloat(self.editor.viewLayout().getCurrentScrollLeft());
        _ = self.line_scroll.scrollToX(wanted);
        self.line_scroll_width = scroll_width;
        self.line_scroll_text_width = text_width;
        self.line_scroll_text_height = text_height;
        const target = self.line_scroll.scrollLeft();
        if ((geometry_changed or target != self.line_scroll_applied) and !self.needs_full_box_rebuild) {
            self.renderSurface().box_tree.markFullRebuild();
            self.needs_full_box_rebuild = true;
        }
        self.line_scroll_applied = target;
        return target;
    }

    /// Brings the ui surface and document in step with the editor viewport.
    /// The surface and retained roots are reused; only the line window is
    /// discarded because the view-line mapping may change with the width.
    fn synchronizeViewport(self: *View) !void {
        const width = self.editor.screen_width;
        const height = self.editor.screen_height;
        if (self.viewport_width == width and self.viewport_height == height) return;

        self.terminal_view_host.viewRef().scrollbarPart().endDrag();
        if (self.mount == null) {
            try self.surface.resize(width, height);
            self.surface.document().tab_size = self.editor.tabSize();
        } else if (self.root_node) |root| {
            var style = root.style().*;
            style.width = .{ .cells = @floatFromInt(width) };
            style.height = .{ .cells = @floatFromInt(height) };
            try root.setStyle(style);
        }
        self.viewport_width = width;
        self.viewport_height = height;
        self.applyTopInset();
        self.terminal_view_host.viewRef().getViewLines().clearWindow();
        self.needs_full_box_rebuild = true;
    }

    /// Resets the theme-dependent document roots; the next render recreates
    /// them because the registry colors are cached per document.
    /// The editor view contract exposes the platform color-theme interface;
    /// retained terminal painting uses the concrete palette internally.
    pub fn themeColors(self: *View) ?@import("../vs/platform/theme/common/themeService.zig").IColorTheme {
        return if (self.theme_colors) |palette| palette.interface() else null;
    }

    /// Host boundary: recover the workbench palette from the platform
    /// contract before handing it to the retained view.
    pub fn setThemeColors(self: *View, theme: ?@import("../vs/platform/theme/common/themeService.zig").IColorTheme) void {
        const palette = if (theme) |value| theme_colors_mod.ThemeColors.fromInterface(value) else null;
        self.setPalette(palette);
    }

    /// The terminal DOM retains editor accessibility metadata even though
    /// it cannot expose the browser's platform accessibility tree.
    pub fn setAriaLabel(self: *View, label: []const u8) !void {
        if (std.mem.eql(u8, self.aria_label orelse "Editor content", label)) return;
        const copy = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(copy);
        if (self.root_node) |root| try root.setAttribute("aria-label", label);
        if (self.aria_label) |old| self.allocator.free(old);
        self.aria_label = copy;
        self.invalidate();
    }

    fn setPalette(self: *View, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.theme_colors = palette;
        self.editor.on_did_change_color_theme.fire(self.themeColors()) catch {};
        // The host forwards the scheme through the ported ViewThemeChangedEvent
        // so ViewLines and every registered part refresh their theme snapshot.
        _ = self.terminal_view_host.setColorTheme(if (palette) |colors| colors.theme.theme_type else .DARK);
        if (self.owns_surface) {
            editor_contrib_css.hover.registerTheme(self.surface.document(), theme_colors_mod.ThemeColors.hoverTheme(palette)) catch {};
            editor_contrib_css.parameter_hints.registerTheme(self.surface.document(), editor_contrib_css.parameter_hints.resolveTheme(self.themeColors())) catch {};
            editor_contrib_css.rename.registerTheme(self.surface.document(), editor_contrib_css.rename.resolveTheme(self.themeColors())) catch {};
            editor_contrib_css.light_bulb.registerTheme(self.surface.document(), editor_contrib_css.light_bulb.resolveTheme(self.themeColors())) catch {};
            editor_contrib_css.message.registerTheme(self.surface.document(), editor_contrib_css.message.resolveTheme(self.themeColors())) catch {};
        }
        self.ghost_text.editor_foreground = if (palette) |colors| colors.color("editor.foreground", .{ 212, 212, 212 }) else color(.{ 212, 212, 212 });
        self.ghost_text.foreground = if (palette) |colors| colors.color("editorGhostText.foreground", .{ 128, 128, 128 }) else color(.{ 128, 128, 128 });
        self.ghost_text.background = if (palette) |colors| if (colors.hasColor("editorGhostText.background")) colors.color("editorGhostText.background", .{ 0, 0, 0 }) else null else null;
        self.ghost_text.removed_background = if (palette) |colors| if (colors.hasColor("inlineEdit.modifiedChangedTextBackground")) colors.color("inlineEdit.modifiedChangedTextBackground", .{ 0, 0, 0 }) else null else null;
        self.terminal_view_host.viewRef().marginPart().setTheme(marginTheme(palette));
        if (self.editor.getInstantiatedContribution(SuggestController)) |suggest| {
            suggest.setTheme(.{ .icons = if (palette) |colors| colors.icons else null });
        }
        self.terminal_view_host.setWordWrapIndicatorColor(themedColor(palette, "editorWordWrapIndicator.foreground", .{ 150, 150, 150 }));
        self.terminal_view_host.viewRef().scrollbarPart().setTheme(.{
            .track = themedColor(palette, "editor.background", .{ 30, 30, 30 }),
            .thumb = themedColor(palette, "scrollbarSlider.background", .{ 108, 108, 108 }),
            .thumb_hover = themedColor(palette, "scrollbarSlider.hoverBackground", .{ 160, 160, 160 }),
            .thumb_active = themedColor(palette, "scrollbarSlider.activeBackground", .{ 200, 200, 200 }),
        });
        self.terminal_view_host.viewRef().scrollbarPart().overview.setCursorColors(
            overviewCursorColor(palette, "editorCursor.foreground", .{ 200, 200, 200 }),
            overviewCursorColor(palette, "editorMultiCursor.secondary.foreground", .{ 86, 70, 26 }),
        );
        self.clearPaintStyles();
        self.refreshBracketHighlightColors();
        self.document_ready = false;
        self.invalidate();
    }

    /// Drops every retained chrome pointer when the document that owns the
    /// nodes is cleared or replaced. The nodes themselves are not touched.
    fn resetChromeRoots(self: *View) void {
        self.terminal_view_host.viewRef().view_zones.resetNodes();
        self.terminal_view_host.viewRef().marginPart().resetNodes();
        self.terminal_view_host.viewRef().scrollbarPart().resetNodes();
        self.chrome_root = null;
        self.gutter_root = null;
        self.zone_content_root = null;
        self.zone_margin_root = null;
        self.scrollbar_root = null;
        self.overlay_widgets_root = null;
        self.content_widgets_root = null;
        self.overflowing_content_widgets_root = null;
        self.overflowing_overlay_widgets_root = null;
        self.status_root = null;
        self.status_bar = null;
        self.status_left_text = null;
        self.status_right_box = null;
        self.status_right_text = null;
        self.status_signature = 0;
        self.status_active = false;
        self.status_row = 0;
    }

    fn clearPaintStyles(self: *View) void {
        var iterator = self.paint_styles.iterator();
        while (iterator.next()) |entry| {
            if (entry.key_ptr.class.len > 0) self.allocator.free(entry.key_ptr.class);
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.paint_styles.clearRetainingCapacity();
    }

    /// Rebuilds the bracket color pool from the active theme. Upstream's
    /// theming participant filters missing/transparent colors and cycles the
    /// remaining ones, so levels 4..6 fall back to the first colors in the
    /// default themes instead of painting transparent cells. The same pass
    /// refreshes the per-level guide colors.
    fn refreshBracketHighlightColors(self: *View) void {
        const fallback = bracketFallbackPalette(self.theme_colors);
        self.bracket_highlight_color_count = 0;
        for (bracket_highlight_ids, 0..) |id, index| {
            var resolved: ?ui.Color = null;
            if (self.theme_colors) |palette| {
                if (palette.rawColor(id)) |raw| {
                    if (raw.a > 0.001) resolved = palette.compositeColor(raw);
                } else if (index < fallback.levels.len) {
                    resolved = color(fallback.levels[index]);
                }
            } else if (index < fallback.levels.len) {
                resolved = color(fallback.levels[index]);
            }
            self.bracket_highlight_by_level[index] = resolved;
            if (resolved) |value| {
                self.bracket_highlight_colors[self.bracket_highlight_color_count] = value;
                self.bracket_highlight_color_count += 1;
            }
        }
        self.unexpected_bracket_color = if (self.theme_colors) |palette|
            palette.color("editorBracketHighlight.unexpectedBracket.foreground", fallback.unexpected)
        else
            color(fallback.unexpected);
        self.refreshBracketGuideColors();
        self.refreshIndentGuideColors();
    }

    /// Upstream `indentGuides.ts` derives bracket-pair guide colors from the
    /// same-level bracket highlight color when the guide-specific color is
    /// transparent/missing: 30% opacity for inactive guides and the full
    /// color for the active pair.
    fn refreshBracketGuideColors(self: *View) void {
        self.bracket_guide_color_count = 0;
        for (0..bracket_guide_ids.len) |index| {
            const bracket_color = self.bracket_highlight_by_level[index];
            const guide = self.resolveThemeColor(bracket_guide_ids[index]);
            const active_guide = self.resolveThemeColor(bracket_guide_active_ids[index]);
            var inactive: ?ui.Color = guide;
            if (inactive == null) {
                if (bracket_color) |value| inactive = self.fadedColor(value, 0.3);
            }
            var active: ?ui.Color = active_guide;
            if (active == null) active = bracket_color;
            if (inactive != null and active != null) {
                self.bracket_guide_colors[self.bracket_guide_color_count] = .{ .inactive = inactive.?, .active = active.? };
                self.bracket_guide_color_count += 1;
            }
        }
    }

    /// Upstream `indentGuides.ts`: `editorIndentGuide.backgroundN` and
    /// `activeBackgroundN` form a cycled pool; the deprecated ids supply
    /// level 1 when the numbered ids are absent. Default themes only define
    /// level 1, so indentation guides stay a single gray unless a theme opts
    /// into per-level colors.
    fn refreshIndentGuideColors(self: *View) void {
        self.indent_guide_color_count = 0;
        for (0..indent_guide_ids.len) |index| {
            var inactive = self.resolveThemeColor(indent_guide_ids[index]);
            var active = self.resolveThemeColor(indent_guide_active_ids[index]);
            if (index == 0) {
                if (inactive == null) inactive = self.resolveThemeColor("editorIndentGuide.background");
                if (active == null) active = self.resolveThemeColor("editorIndentGuide.activeBackground");
            }
            if (inactive != null and active != null) {
                self.indent_guide_colors[self.indent_guide_color_count] = .{ .inactive = inactive.?, .active = active.? };
                self.indent_guide_color_count += 1;
            }
        }
        if (self.indent_guide_color_count == 0) {
            self.indent_guide_colors[0] = .{
                .inactive = color(indent_guide_color),
                .active = color(indent_guide_active_color),
            };
            self.indent_guide_color_count = 1;
        }
    }

    fn resolveThemeColor(self: *const View, id: []const u8) ?ui.Color {
        const palette = self.theme_colors orelse return null;
        const raw = palette.rawColor(id) orelse return null;
        if (raw.a <= 0.001) return null;
        return palette.compositeColor(raw);
    }

    fn fadedColor(self: *const View, value: ui.Color, alpha: f32) ui.Color {
        const background = if (self.theme_colors) |palette| palette.background else color([3]u8{ 30, 30, 33 });
        return fadeOver(value, alpha, background);
    }

    /// Uniform color for rendered whitespace. Upstream's `mtkw` rule uses
    /// `editorWhitespace.foreground`; themes without it inherit the text color
    /// in the browser, which looks too strong in a terminal cell, so the
    /// fallback is the default foreground dimmed over the editor background.
    fn whitespaceColor(self: *const View) ui.Color {
        if (self.resolveThemeColor(whitespace_foreground_id)) |value| return value;
        const foreground = if (self.theme_colors) |palette|
            palette.foreground
        else
            color(default_text_color);
        return self.fadedColor(foreground, whitespace_fallback_alpha);
    }

    /// Extracts the `lvl-N` suffix from an upstream guide class name.
    fn guideLevel(class_name: []const u8) usize {
        const marker = "lvl-";
        const index = std.mem.lastIndexOf(u8, class_name, marker) orelse return 0;
        var value: usize = 0;
        var i = index + marker.len;
        while (i < class_name.len and class_name[i] >= '0' and class_name[i] <= '9') : (i += 1) {
            value = value * 10 + (class_name[i] - '0');
        }
        return value;
    }

    fn bracketGuideColors(self: *const View, level: usize, active: bool) ?ui.Color {
        if (self.bracket_guide_color_count == 0) return null;
        const colors = self.bracket_guide_colors[level % self.bracket_guide_color_count];
        return if (active) colors.active else colors.inactive;
    }

    fn indentGuideColors(self: *const View, level: usize) GuideColors {
        return self.indent_guide_colors[level % self.indent_guide_color_count];
    }

    /// Applies `editor.*` view settings to the ported options and dispatches a
    /// configuration-change view event, then schedules a rebuild. Model-level
    /// settings are applied by the owning editor.
    /// Each mounted editor configuration listens to the global TabFocus
    /// event, in addition to its validated resource/language option.
    pub fn bindTabFocus(self: *View, mode: *@import("../vs/editor/browser/config/tabFocus.zig").TabFocus) !void {
        if (self.tab_focus == mode and self.tab_focus_listener != null) return;
        if (self.tab_focus) |old| if (self.tab_focus_listener) |id| old.on_did_change_tab_focus.unlisten(id);
        self.tab_focus = mode;
        self.tab_focus_listener = null;
        self.editor.tab_focus = mode;
        self.tab_focus_listener = try mode.on_did_change_tab_focus.listen(self, onTabFocusChanged);
        try onTabFocusChanged(mode.getTabFocusMode(), self);
    }

    fn onTabFocusChanged(_: bool, self: *View) !void {
        const effective = self.editor.getTabFocusMode();
        if (self.terminal_view_host.options.get(.tabFocusMode) == effective) return;
        self.terminal_view_host.options.set(.tabFocusMode, effective);
        var changed: terminal_editor_config.ChangeSet = @splat(false);
        changed[@backingInt(editor_options.EditorOption.tabFocusMode)] = true;
        const source = editor_options.ConfigurationChangedEvent.init(&changed);
        self.editor.emitViewEvent(.{ .ViewConfigurationChanged = view_events.ViewConfigurationChangedEvent.init(source) });
        for (self.configuration_listeners.items) |listener| listener.notify(listener.context, source);
        self.invalidate();
    }

    pub fn applyEditorSettings(
        self: *View,
        reader: terminal_editor_config.Reader,
        language_id: ?[]const u8,
        resource: ?[]const u8,
    ) !bool {
        var changed: terminal_editor_config.ChangeSet = undefined;
        if (!self.terminal_view_host.applyEditorSettings(reader, language_id, resource, &changed)) return false;
        // Configuration changes are a view event, so dispatch them through the
        // editor: every part registered with the `ViewContext` (including
        // `ViewLines`, which caches `ViewLineOptions` per line) receives them,
        // exactly like the upstream view-model event flow. Calling the concrete
        // `View` method directly skipped `ViewLines`, leaving line options such
        // as `renderWhitespace` stale.
        const source = editor_options.ConfigurationChangedEvent.init(&changed);
        const event = view_events.ViewConfigurationChangedEvent.init(source);
        self.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });
        for (self.configuration_listeners.items) |listener| listener.notify(listener.context, source);
        self.document_ready = false;
        self.invalidate();
        return true;
    }

    /// Composite-editor overrides share the normal option event path. The
    /// deciding policy is in the composite, not the terminal view.
    pub fn applySubEditorOptionOverrides(self: *View, glyph_margin: ?bool, sticky_scroll: ?bool, code_lens: ?bool) void {
        var changed: terminal_editor_config.ChangeSet = undefined;
        if (!self.terminal_view_host.setSubEditorOptionOverrides(glyph_margin, sticky_scroll, code_lens, &changed)) return;
        const source = editor_options.ConfigurationChangedEvent.init(&changed);
        self.editor.emitViewEvent(.{ .ViewConfigurationChanged = view_events.ViewConfigurationChangedEvent.init(source) });
        for (self.configuration_listeners.items) |listener| listener.notify(listener.context, source);
        self.document_ready = false;
        self.invalidate();
    }

    pub fn inheritEmbeddedOptions(self: *View, parent: *const TerminalViewHost) void {
        if (parent.editor.tab_focus) |mode| self.bindTabFocus(mode) catch {};
        var changed: terminal_editor_config.ChangeSet = undefined;
        self.terminal_view_host.inheritEmbeddedOptions(parent, &changed);
        const source = editor_options.ConfigurationChangedEvent.init(&changed);
        self.editor.emitViewEvent(.{ .ViewConfigurationChanged = view_events.ViewConfigurationChangedEvent.init(source) });
        for (self.configuration_listeners.items) |listener| listener.notify(listener.context, source);
        self.document_ready = false;
        self.invalidate();
    }

    /// Port of `CodeEditorWidget.updateOptions({ lineNumbers })` for the zen
    /// mode transition. Unlike `applyEditorSettings`, this touches only the
    /// line-number option and dispatches the same
    /// `ViewConfigurationChangedEvent` so `ViewLines` and the gutter update
    /// immediately. The configured value is restored by the next
    /// `applyEditorSettings`.
    pub fn applyLineNumbersOverride(self: *View, render_type: editor_options.RenderLineNumbersType) !void {
        if (!self.terminal_view_host.setLineNumbersOption(render_type)) return;
        var changed: terminal_editor_config.ChangeSet = undefined;
        @memset(changed[0..], false);
        changed[@backingInt(editor_options.EditorOption.lineNumbers)] = true;
        const source = editor_options.ConfigurationChangedEvent.init(&changed);
        const event = view_events.ViewConfigurationChangedEvent.init(source);
        self.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });
        for (self.configuration_listeners.items) |listener| listener.notify(listener.context, source);
        self.document_ready = false;
        self.invalidate();
    }

    /// Content background for the current-line highlight. `gutter` and `none`
    /// leave the content background untouched. The focus-only variant follows
    /// the forwarded View focus state.
    fn currentLineBackground(self: *const View) ?ui.Color {
        if (self.terminal_view_host.options.get(.renderLineHighlightOnlyWhenFocus) and
            !self.terminal_view_host.viewRef().isFocused())
        {
            return null;
        }
        const focused = self.terminal_view_host.viewRef().isFocused();
        return switch (self.terminal_view_host.options.get(.renderLineHighlight)) {
            .none, .gutter => null,
            .line, .all => if (self.theme_colors) |palette|
                if (focused)
                    palette.color("editor.lineHighlightBackground", current_line_background)
                else
                    palette.color("editor.inactiveLineHighlightBackground", current_line_background)
            else
                color(current_line_background),
        };
    }

    /// Port of the upstream `View.render(now, everything)` entry point.
    /// `now=false` only records that a render is pending; the terminal host
    /// has no animation-frame scheduler, so the caller flushes on paint.
    pub fn render(self: *View, now: bool, everything: bool) !void {
        if (everything or !now) self.invalidate();
        if (!now or !self.needsRender()) return;
        try self.ensureSurface();
        try self.flushAccumulatedAndRenderNow();
    }

    /// Host convenience used after an input batch: force one immediate render
    /// pass even when no view event marked the document dirty. This is the
    /// terminal equivalent of `render(now, everything)` without forcing a
    /// whole box-tree rebuild.
    pub fn refresh(self: *View) !void {
        self.invalidate();
        try self.render(true, false);
    }

    /// The text row of a model position, or null when it is outside the
    /// viewport. Content widgets use this to decide above/below placement.
    /// Exact surface cell for a model position: gutter, horizontal scroll,
    /// tabs, wide glyphs and wrapped lines are resolved through the same
    /// view-line mapping as pointer placement.
    pub fn cellForModelPosition(self: *View, position: Position) ?Cell {
        self.ensureRendered() catch return null;
        const view_position = self.editor.viewPositionOfModelPosition(position);
        const top = self.editor.topViewLine();
        if (view_position.lineNumber < top or view_position.lineNumber >= top + self.editor.textHeight()) return null;
        const gutter = self.editor.gutterWidth();
        var low: usize = gutter;
        var high: usize = self.editor.screen_width;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const mapped = self.positionAtCell(view_position.lineNumber, mid) catch return null;
            if (mapped.column < view_position.column) low = mid + 1 else high = mid;
        }
        if (low >= self.editor.screen_width) return null;
        const mapped = self.positionAtCell(view_position.lineNumber, low) catch return null;
        // A word left of the horizontal scroll window has no visible cell.
        if (mapped.column > view_position.column) return null;
        return .{
            .row = view_position.lineNumber - top + self.top_inset_rows,
            .col = low,
        };
    }

    pub const WordRect = struct {
        range: Range,
        cell: Cell,
    };

    /// Visible word starts in the current editor area, using the same word
    /// class as Helix's `gw` (word characters, at least two graphemes).
    pub fn visibleWordRects(self: *View, allocator: std.mem.Allocator) ![]WordRect {
        self.ensureRendered() catch return &.{};
        const model = self.editor.model;
        const top = self.editor.topViewLine();
        const bottom = top + self.editor.textHeight();
        var result: std.ArrayList(WordRect) = .empty;
        errdefer result.deinit(allocator);
        var last_model_line: usize = 0;
        var view_line = top;
        while (view_line < bottom) : (view_line += 1) {
            const model_line = self.editor.modelLineNumber(view_line);
            if (model_line == last_model_line) continue;
            last_model_line = model_line;
            const content_string = model.getLineContent(model_line) catch continue;
            defer content_string.deinit();
            const content = content_string.items;
            const line_offset = model.getOffsetAt(Position.init(model_line, 1));
            var index: usize = 0;
            var run_start: usize = 0;
            var run_end: usize = 0;
            var run_chars: usize = 0;
            var in_word = false;
            while (index < content.len) {
                const len = std.unicode.utf8ByteSequenceLength(content[index]) catch 1;
                const codepoint = std.unicode.utf8Decode(content[index .. index + len]) catch content[index];
                const ascii_word = codepoint < 0x80 and std.ascii.isAlphanumeric(@as(u8, @intCast(codepoint)));
                const word = ascii_word or codepoint == '_' or codepoint >= 0x80;
                if (word) {
                    if (!in_word) {
                        run_start = index;
                        run_chars = 0;
                        in_word = true;
                    }
                    run_chars += 1;
                    run_end = index + len;
                } else if (in_word) {
                    if (run_chars >= 2) {
                        const start = model.getPositionAt(line_offset + run_start);
                        const end = model.getPositionAt(line_offset + index);
                        if (self.cellForModelPosition(start)) |cell| try result.append(allocator, .{
                            .range = Range.fromPositions(start, end),
                            .cell = cell,
                        });
                    }
                    in_word = false;
                }
                index += len;
            }
            if (in_word and run_chars >= 2) {
                const start = model.getPositionAt(line_offset + run_start);
                const end = model.getPositionAt(line_offset + run_end);
                if (self.cellForModelPosition(start)) |cell| try result.append(allocator, .{
                    .range = Range.fromPositions(start, end),
                    .cell = cell,
                });
            }
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn visibleRowOf(self: *View, position: Position) ?usize {
        const view_position = self.editor.viewPositionOfModelPosition(position);
        return self.editor.visibleRowOfViewLine(view_position.lineNumber);
    }

    /// Gives the keyboard back to the editor after a content widget closes.
    pub fn attachStickyMenuServices(
        self: *View,
        service: @import("../vs/platform/contextview/browser/contextMenuService.zig").IContextMenuService,
        commands: @import("../vs/editor/common/languages.zig").CommandHost,
    ) void {
        self.sticky_menu_service = service;
        self.sticky_commands = commands;
    }

    pub fn attachStickyDefinition(
        self: *View,
        context: *anyopaque,
        go: *const fn (context: *anyopaque, position: @import("../vs/editor/common/core/position.zig").Position) void,
        has: ?*const fn (context: *anyopaque, position: @import("../vs/editor/common/core/position.zig").Position) bool,
    ) void {
        self.sticky_definition_context = context;
        self.sticky_definition = go;
        self.sticky_has_definition = has;
    }

    fn showStickyContextMenu(self: *View, x: usize, y: usize) !void {
        const service = self.sticky_menu_service orelse return;
        const Menu = @import("../vs/platform/contextview/browser/contextMenuHandler.zig").Menu;
        const Context = struct { view: *View };
        const menu = try Menu.init(self.allocator, Context{ .view = self }, struct {
            fn run(context: *Context, id: []const u8) anyerror!void {
                const commands = context.view.sticky_commands orelse return;
                try commands.execute(commands.context, .{ .id = id });
            }
        }.run);
        errdefer menu.deinit();
        try menu.add("editor.action.toggleStickyScroll", .{ .label = "Toggle Editor Sticky Scroll" });
        const mount_x: usize = if (self.mount) |mount| mount.x else 0;
        const mount_y: usize = if (self.mount) |mount| mount.y else 0;
        try service.showContextMenu(menu, .{ .x = mount_x + x, .y = mount_y + y, .opening_press = true });
    }

    pub fn focusEditor(self: *View) void {
        if (ViewBinding.embeddedFocus(self.editor)) |child| {
            child.view.focusEditor();
            return;
        }
        if (self.requires_mount and self.mount == null) {
            self.pending_text_focus = true;
            return;
        }
        const root = self.ensureEditorRoot() catch return;
        self.pending_text_focus = !root.focus();
    }

    /// The pane can request focus before its first paint. The terminal uses
    /// the visible editor element as its keyboard target. Lines and widgets
    /// are still mounted by render().
    fn ensureEditorRoot(self: *View) !*ui.Node {
        if (self.root_node) |root| return root;
        try self.ensureSurface();
        const doc = self.renderSurface().document();
        const root = try doc.createElement(.div);
        errdefer root.remove();
        try root.addClass(editor_css.code_editor.Class.monaco_editor);
        try root.setAttribute("role", "textbox");
        try root.setAttribute("aria-multiline", "true");
        try root.setAttribute("aria-label", self.aria_label orelse "Editor content");
        root.asElement().focusable = true;
        try root.addEventListener(.{ .context = self, .wheel = onWheel, .focus = onEditorFocus, .blur = onEditorBlur });
        if (self.mount) |mount| {
            _ = try mount.parent.appendChild(root);
            _ = root.retain();
        } else doc.setRoot(root);
        self.root_node = root;
        return root;
    }

    fn onEditorFocus(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *View = @ptrCast(@alignCast(context.?));
        self.textFocusChanged(true);
    }

    fn onEditorBlur(context: ?*anyopaque, _: *ui.FocusEvent) void {
        const self: *View = @ptrCast(@alignCast(context.?));
        self.textFocusChanged(false);
    }

    fn textFocusChanged(self: *View, focused: bool) void {
        if (self.isFocused() == focused) return;
        _ = self.terminal_view_host.viewRef().setFocused(focused);
        self.editor.emitViewEvent(.{ .ViewFocusChanged = .{ .isFocused = focused } });
        self.invalidate();
    }

    pub fn setFocused(self: *View, focused: bool) bool {
        const previous = self.isFocused();
        if (focused) {
            if (!self.hasWidgetFocus()) self.focusEditor();
        } else {
            self.pending_text_focus = false;
            if (self.focusedElement() != null) self.renderSurface().document().blur();
        }
        return previous != self.isFocused();
    }

    pub fn hasWidgetFocus(self: *View) bool {
        return self.focusedElement() != null;
    }

    pub fn isFocused(self: *const View) bool {
        return self.terminal_view_host.viewRef().isFocused();
    }

    /// Prepares the editor's DOM. Standalone views also paint their own frame.
    pub fn paint(self: *View) !void {
        try self.ensureRendered();
        if (self.mount == null) try self.surface.paintFrame();
    }

    pub fn cellBorders(self: *View) bool {
        return self.renderSurface().cellBorders();
    }

    pub fn grid(self: *View) *const ui.CellGrid {
        std.debug.assert(self.owns_surface);
        return self.surface.grid();
    }

    /// Paints the ported `BlockDecorations` ranges into the content layer.
    ///
    /// Upstream creates one positioned DOM block per decoration and styles it
    /// through CSS. The terminal equivalent is one absolute `ui` node per
    /// block; the class-name resolver below is the terminal stand-in for the
    /// upstream CSS rules. Nodes are retained and restyled across frames (T3)
    /// in the block root, which paints after the line/overlay layers like
    /// upstream's `blockOutline`; their borders therefore overprint the text.
    fn paintBlocks(
        self: *View,
        doc: *ui.Document,
        root: *ui.Node,
        host: ?*editorBrowser.RetainedViewPartHost,
        gutter: usize,
        text_width: usize,
        text_height: usize,
    ) !void {
        if (text_height == 0) {
            for (self.block_nodes.items) |node| {
                if (host) |retained| retained.removeSubtree(node);
                node.remove();
            }
            self.block_nodes.clearRetainingCapacity();
            return;
        }

        const blocks = self.terminal_view_host.blockDecorations().blocksSlice();
        var used: usize = 0;
        for (blocks) |block| {
            const style = self.blockStyle(block.class_name) orelse continue;
            const padding = block.padding;
            const top_f = block.top - @as(f64, @floatFromInt(padding[0]));
            const bottom_f = block.bottom + @as(f64, @floatFromInt(padding[2]));
            const top: isize = @max(0, @as(isize, @intFromFloat(@round(top_f))));
            const bottom: isize = @min(
                @as(isize, @intCast(text_height)),
                @as(isize, @intFromFloat(@round(bottom_f))),
            );
            if (bottom <= top) continue;

            const left: isize = @max(
                0,
                @as(isize, @intCast(gutter)) - @as(isize, @intCast(padding[3])),
            );
            const right: isize = @min(
                @as(isize, @intCast(self.editor.screen_width)),
                @as(isize, @intCast(gutter + text_width + padding[1])),
            );
            if (right <= left) continue;

            var width: usize = @intCast(right - left);
            var height: usize = @intCast(bottom - top);

            // Upstream `.blockDecorations-block` uses `box-sizing: border-box`.
            // `ui` sizes the content box, so subtract the border widths from
            // the requested block size. A one-cell block has no room for a
            // full outline; collapse it to a single edge so it stays visible.
            var border = ui.EdgeDecl{};
            if (style.border_color != null) {
                if (width >= 2 and height >= 2) {
                    border = .{ .top = 1, .right = 1, .bottom = 1, .left = 1 };
                    width -= 2;
                    height -= 2;
                } else if (height == 1) {
                    border = .{ .top = 1 };
                    height = 0;
                } else if (width == 1) {
                    border = .{ .left = 1 };
                    width = 0;
                } else {
                    continue;
                }
            }

            // Upstream keeps one node per block decoration and updates its
            // style; retain the same node across frames instead of recreating
            // the DOM (T3).
            var created_new = false;
            const node = blk: {
                if (used < self.block_nodes.items.len) break :blk self.block_nodes.items[used];
                const created = try doc.createElement(.div);
                errdefer created.remove();
                try created.addClass(editor_css.block_decorations.Class.block_decorations_block);
                _ = try root.appendChild(created);
                try self.block_nodes.append(created);
                if (host) |retained| try retained.addSubtree(created);
                created_new = true;
                break :blk created;
            };
            try node.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(left) },
                .top = .{ .cells = @floatFromInt(top) },
                .width = .{ .cells = @floatFromInt(width) },
                .height = .{ .cells = @floatFromInt(height) },
                .background = style.background,
                .border = border,
                .border_color = style.border_color,
            });
            node.setPointerEvents(false);
            if (!created_new) if (host) |retained| try retained.rebuildSubtree(node);
            used += 1;
        }

        // Blocks that disappeared (or fell outside the viewport) release their
        // retained nodes.
        while (self.block_nodes.items.len > used) {
            const node = self.block_nodes.pop().?;
            if (host) |retained| retained.removeSubtree(node);
            node.remove();
        }
    }

    /// Terminal stand-in for the upstream block-decoration CSS classes. Only
    /// the classes with a defined upstream color are mapped; unknown classes
    /// stay invisible, like a class with no CSS rule.
    fn blockStyle(self: *View, class_name: []const u8) ?ui.Style {
        var moved = false;
        var active = false;
        var tokens = std.mem.tokenizeScalar(u8, class_name, ' ');
        while (tokens.next()) |token| {
            if (std.mem.eql(u8, token, "movedOriginal") or std.mem.eql(u8, token, "movedModified")) {
                moved = true;
            } else if (std.mem.eql(u8, token, "currentMove")) {
                active = true;
            }
        }
        if (!moved and !active) return null;

        const border = if (active)
            themedColor(self.theme_colors, @import("../vs/editor/browser/widget/diffEditor/registrations.contribution.zig").diffMoveBorderActive, .{ 255, 165, 0 })
        else
            themedColor(self.theme_colors, @import("../vs/editor/browser/widget/diffEditor/registrations.contribution.zig").diffMoveBorder, .{ 139, 139, 139 });
        return .{ .border_color = border };
    }

    /// Renders the surface diff to an ANSI writer. This is the standalone
    /// preview/read-loop entry point; it is not the upstream `View.render`
    /// orchestration entry point.
    pub fn renderAnsi(self: *View, writer: *std.Io.Writer) !void {
        try self.ensureRendered();
        try self.surface.render(writer, .{ .synchronized = true });
    }

    /// The computed pointer shape under an editor-relative cell. Content text
    /// resolves to `.text`; the chrome roots and widget styles override it.
    pub fn pointerAt(self: *View, x: usize, y: usize) !ui.Pointer {
        try self.ensureRendered();
        const mount = self.mount orelse return (try self.surface.pointerAt(x, y)) orelse .default;
        return (try mount.surface.pointerAt(mount.x + x, mount.y + y)) orelse .default;
    }

    /// Records the pointer shape for the next `render`. Returns true when it
    /// changed, so the read-only preview can request a redraw.
    pub fn setPointer(self: *View, shape: ui.Pointer) bool {
        return self.surface.setPointer(shape);
    }

    /// Enables OSC 22 emission for the standalone preview.
    pub fn setPointerShapes(self: *View, enabled: bool) void {
        self.pointer_shapes = enabled;
        if (self.owns_surface) self.surface.setPointerShapes(enabled);
    }

    pub const CursorPresentation = struct {
        cell: Cell,
        shape: ui.screen.CursorShape,
        blinking: bool,
    };

    /// The hardware cursor cell and DECSCUSR presentation for the primary
    /// caret, valid after the render pass. Null when the caret is hidden or
    /// outside the text area.
    pub fn cursorPresentation(self: *View) ?CursorPresentation {
        if (!self.cursor_visible) return null;
        return .{
            .cell = self.cursorCell() orelse return null,
            .shape = self.cursor_shape,
            .blinking = self.cursor_blinking,
        };
    }

    /// The hardware cursor cell, valid after the render pass has laid the tree
    /// out. Returns null when the caret is outside the text area.
    pub fn cursorCell(self: *View) ?Cell {
        self.ensureRendered() catch return null;
        if (ViewBinding.embeddedFocus(self.editor)) |child| {
            if (!child.view.isMounted()) return null;
            const cursor = child.view.cursorCell() orelse return null;
            const parent = self.surfaceContext();
            const inner = child.view.surfaceContext();
            const col = inner.x + cursor.col;
            const row = inner.y + cursor.row;
            if (col < parent.x or row < parent.y or col >= parent.x + self.editor.screen_width or row >= parent.y + self.editor.screen_height) return null;
            return .{ .row = row - parent.y, .col = col - parent.x };
        }
        // A focused widget supplies its own cursor through the composed surface.
        if (self.focusedElement()) |node| if (node != self.root_node) return null;
        const row = self.cursor_row orelse return null;
        const rows = self.editor.screen_height;
        const cols = self.editor.screen_width;
        if (row >= rows) return null;
        const visible_row = row + self.top_inset_rows;
        if (visible_row >= rows) return null;
        const right = @min(cols, self.editor.textAreaRight());
        const col = @min(self.cursor_col, right -| 1);
        // Overlay widgets (sticky scroll, find) cover the cells beneath them.
        // Hide the hardware cursor when it would be painted under a widget.
        for (self.terminal_view_host.viewRef().overlayWidgets().entries.items) |entry| {
            if (entry.contains(col, visible_row)) return null;
        }
        return .{ .row = visible_row, .col = col };
    }

    pub fn stickyScrollHostPtr(self: *View) *anyopaque {
        self.sticky_host_storage = self.stickyScrollHost();
        return @ptrCast(&self.sticky_host_storage);
    }

    pub fn stickyScrollHost(self: *View) @import("../vs/editor/contrib/stickyScroll/browser/stickyScrollHost.zig").StickyScrollHost {
        const Host = @import("../vs/editor/contrib/stickyScroll/browser/stickyScrollHost.zig").StickyScrollHost;
        const Colors = @import("../vs/editor/contrib/stickyScroll/browser/stickyScrollWidget.zig").Colors;
        const Callbacks = struct {
            fn get(context: *anyopaque) *View {
                return @ptrCast(@alignCast(context));
            }
            fn requestFrame(context: *anyopaque) void {
                get(context).invalidate();
            }
            fn focusEditor(context: *anyopaque) void {
                get(context).focusEditor();
            }
            fn showContextMenu(context: *anyopaque, x: usize, y: usize) void {
                get(context).showStickyContextMenu(x, y) catch {};
            }
            fn goToDefinition(context: *anyopaque, position: @import("../vs/editor/common/core/position.zig").Position) void {
                const view = get(context);
                if (view.sticky_definition) |go| {
                    if (view.sticky_definition_context) |target| go(target, position);
                }
            }
            fn hasDefinition(context: *anyopaque, position: @import("../vs/editor/common/core/position.zig").Position) bool {
                const view = get(context);
                const has = view.sticky_has_definition orelse return false;
                return if (view.sticky_definition_context) |target| has(target, position) else false;
            }
            fn colors(context: *anyopaque) Colors {
                const fallback_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
                const fallback_hover = ui.Color{ .r = 42, .g = 45, .b = 46 };
                const fallback_line_number = ui.Color{ .r = 110, .g = 110, .b = 110 };
                const view = get(context);
                if (view.theme_colors) |palette| {
                    return .{
                        .background = palette.colorOr("editorStickyScroll.background", palette.background),
                        .fold_collapsed = theme_colors_mod.treeTwistie(palette, false),
                        .fold_expanded = theme_colors_mod.treeTwistie(palette, true),
                        .gutter_background = palette.colorOr("editorStickyScrollGutter.background", palette.background),
                        .hover_background = palette.colorOr("editorStickyScrollHover.background", fallback_hover),
                        .line_number = palette.color("editorLineNumber.foreground", .{
                            fallback_line_number.r,
                            fallback_line_number.g,
                            fallback_line_number.b,
                        }),
                        .border = palette.colorOr("editorStickyScroll.border", palette.color("focusBorder", .{ 0x00, 0x7f, 0xd4 })),
                        .shadow = palette.colorOr("editorStickyScroll.shadow", palette.color("widget.shadow", .{ 0, 0, 0 })),
                    };
                }
                return .{
                    .background = fallback_background,
                    .gutter_background = fallback_background,
                    .hover_background = fallback_hover,
                    .line_number = fallback_line_number,
                };
            }
        };
        return Host.init(self.terminal_view_host, .{
            .context = self,
            .style_fn = self.lineStyleFunction(),
            .decoration_bits_fn = self.decorationBitsFunction(),
            .colors = Callbacks.colors,
            .request_frame = Callbacks.requestFrame,
            .focus_editor = Callbacks.focusEditor,
            .show_context_menu = Callbacks.showContextMenu,
            .go_to_definition = Callbacks.goToDefinition,
            .has_definition = Callbacks.hasDefinition,
        });
    }

    /// Terminal cell style adapter for a rendered view-line part. Sticky
    /// scroll reuses it so its header rows get the same syntax/bracket colors
    /// as ordinary lines.
    pub fn lineStyleFunction(self: *View) view_line_mod.ViewLine.PartStyleFn {
        return .{ .context = self, .apply = paintStyleThunk };
    }

    /// Shared paint style for a rendered part, keyed by the CSS-class analogue
    /// (token color + attributes + decoration classes + cell flags). Equal
    /// styles are one object in the text-node DOM.
    fn paintStyleForPart(
        self: *View,
        part: line_renderer.RenderedPart,
        flag: u32,
    ) !*const ui.style.PaintStyle {
        var attrs: u8 = 0;
        if (part.bold) attrs |= 1;
        if (part.italic) attrs |= 2;
        if (part.underline) attrs |= 4;
        if (part.strikethrough) attrs |= 8;
        if (part.is_control) attrs |= 16;
        if (part.is_overflow) attrs |= 32;
        const focused = self.terminal_view_host.viewRef().isFocused();
        const key = PaintStyleKey{
            .foreground = part.foreground,
            .attrs = attrs,
            .flags = flag,
            .is_whitespace = part.is_whitespace,
            .focused = focused,
            .class = part.decoration_class orelse "",
        };
        if (self.paint_styles.get(key)) |style| return style;

        var value = paintOfPart(part);
        applyFlagPaint(&value, flag, self.theme_colors, focused);
        // Upstream's colorization classes set the foreground while find/bracket
        // decorations only add a background/border, so the rainbow color
        // survives a highlight.
        if (part.decoration_class) |classes| {
            applyBracketHighlightPaint(&value, classes, self);
            @import("../vs/editor/contrib/inlayHints/browser/inlayHintsContribution.zig").applyPaint(&value, classes, @import("../vs/editor/contrib/inlayHints/browser/inlayHintsContribution.zig").resolveTheme(self.themeColors()));
        }
        // `viewLines.css` gives `mtkw` its own color with `!important`: uniform
        // whitespace wins over token, selection and bracket colors.
        if (part.is_whitespace) value.color = self.whitespaceColor();
        // Upstream `mtkcontrol` is white on dark red with `!important`, and
        // `mtkoverflow` is the button-styled "Show more" control.
        if (part.is_control) {
            value.color = color(.{ 255, 255, 255 });
            value.background = color(.{ 150, 0, 0 });
        } else if (part.is_overflow) {
            value.color = themedColor(self.theme_colors, "button.foreground", .{ 255, 255, 255 });
            value.background = themedColor(self.theme_colors, "button.background", .{ 14, 99, 156 });
        }

        const class_copy = if (key.class.len > 0) try self.allocator.dupe(u8, key.class) else "";
        errdefer if (class_copy.len > 0) self.allocator.free(class_copy);
        const style = try self.allocator.create(ui.style.PaintStyle);
        errdefer self.allocator.destroy(style);
        style.* = value;
        try self.paint_styles.put(self.allocator, .{
            .foreground = key.foreground,
            .attrs = key.attrs,
            .flags = key.flags,
            .is_whitespace = key.is_whitespace,
            .focused = key.focused,
            .class = class_copy,
        }, style);
        return style;
    }

    /// Maps a view-line decoration class list to terminal cell flags. Sticky
    /// scroll passes this to `ViewLine.paint` so inline decorations on a
    /// header line keep their cell styling.
    pub fn decorationBitsFunction(self: *View) *const fn (classes: []const u8) u32 {
        _ = self;
        return decorationBits;
    }

    /// Whether no overlay or content widget owns the keyboard. Word
    /// occurrence highlighting follows the editor's text focus.
    pub fn hasEditorFocus(self: *const View) bool {
        for (self.terminal_view_host.viewRef().overlayWidgets().widgets.items) |overlay| {
            if (overlay.is_focused(overlay.context)) return false;
        }
        for (self.terminal_view_host.viewRef().contentWidgets().widgets.items) |widget| {
            if (widget.is_focused(widget.context)) return false;
        }
        return true;
    }

    /// Port of upstream `View._flushAccumulatedAndRenderNow`: prepare the
    /// editor, render the visible lines, then the retained chrome parts and
    /// their boxes.
    fn flushAccumulatedAndRenderNow(self: *View) !void {
        self.render_count += 1;
        // Reserve or release the glyph-margin cell before the frame computes
        // its gutter and wrapping geometry.
        self.terminal_view_host.prepareFrame();
        const tree = self.renderSurface().box_tree;
        const restore_invalidation = tree.auto_invalidate;
        if (self.mount != null) {
            if (tree.needs_rebuild) self.needs_full_box_rebuild = true;
            tree.setAutoInvalidate(false);
        }
        defer if (self.mount != null) tree.setAutoInvalidate(restore_invalidation);
        try self.synchronizeViewport();
        const editor = self.editor;
        editor.setScrollbarWidth(overviewRulerWidth(editor));
        self.scrollbar_width = editor.scrollbar_width;
        editor.ensureTokensVisible();
        // The cursor is revealed by cursor moves and edits, not on every
        // rebuild: a wheel scroll is allowed to leave it off-screen.
        _ = editor.scrollViewLines(0);

        {
            const matching = @import("../vs/editor/contrib/bracketMatching/browser/bracketMatching.zig");
            const bracket_data = try matching.updateBracketMatches(editor, self.hasEditorFocus());
            const bracket_generation = if (matching.BracketMatchingContribution.get(editor)) |controller| controller.matchGeneration() else 0;
            if (self.last_bracket_generation == null or self.last_bracket_generation.? != bracket_generation) {
                var bracket_decorations = std.array_list.Managed(editorBrowser.Decoration).init(self.allocator);
                defer bracket_decorations.deinit();
                // `editor.matchBrackets: "never"` drops the highlight but still
                // advances the generation so the previous decorations are cleared.
                if (self.terminal_view_host.options.get(.matchBrackets) != .never) {
                    for (bracket_data) |entry| {
                        const brackets = entry.brackets orelse continue;
                        const overview = entry.options == .with_overview_ruler;
                        try bracket_decorations.append(.{
                            .range = brackets[0],
                            .kind = .bracket_match,
                            .show_in_overview_ruler = overview,
                        });
                        try bracket_decorations.append(.{
                            .range = brackets[1],
                            .kind = .bracket_match,
                            .show_in_overview_ruler = overview,
                        });
                    }
                }
                try self.replaceModelDecorations(DecorationOwner.bracket, bracket_decorations.items);
                self.last_bracket_generation = bracket_generation;
            }
        }

        const doc = self.renderSurface().document();
        if (!self.document_ready) {
            self.terminal_view_host.viewRef().contentWidgets().prepareNodeReset();
            self.terminal_view_host.viewRef().overlayWidgets().prepareNodeReset(true);
            self.terminal_view_host.viewRef().view_zones.prepareNodeReset();
            self.terminal_view_host.viewRef().view_zones.releaseRetiredNodes(null);
            self.line_scroll_ready = false;
            self.terminal_view_host.viewRef().getViewLines().flushWindow();
            const root = try self.ensureEditorRoot();
            root.clearChildren();
            self.resetChromeRoots();
            try root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = if (self.mount) |mount| @floatFromInt(mount.left) else 0 },
                .top = .{ .cells = 0 },
                .width = .{ .cells = @floatFromInt(self.editor.screen_width) },
                .height = .{ .cells = @floatFromInt(self.editor.screen_height) },
                .background = if (self.theme_colors) |palette| palette.background else null,
                // The editor content is text: blank cells beyond a line still
                // show the I-beam because they hit the root. Chrome roots
                // override this with the terminal default.
                .pointer = .text,
            });
            const overflow_guard = try doc.createElement(.div);
            try overflow_guard.addClass(editor_css.code_editor.Class.overflow_guard);
            try overflow_guard.setStyle(.{ .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
            _ = try root.appendChild(overflow_guard);
            const zone_content_root = try doc.createElement(.div);
            try zone_content_root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
            });
            _ = try overflow_guard.appendChild(zone_content_root);
            self.zone_content_root = zone_content_root;

            const content_root = try doc.createElement(.div);
            try content_root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
                .pointer = .text,
            });
            content_root.setPointerEvents(false);
            _ = try overflow_guard.appendChild(content_root);

            self.line_scroll_applied = 0;
            self.line_scroll_width = 0;
            self.line_scroll_text_width = 0;
            self.line_scroll_text_height = 0;
            try self.line_scroll.init(doc, content_root, .{
                .width = 1,
                .height = 1,
                .content_width = 1,
                .content_height = 1,
                .scrollbar = false,
                .horizontal_scrollbar = false,
                .handle_mouse_wheel = false,
            });
            self.line_scroll_ready = true;
            try self.line_scroll.contentNode().addClass(editor_css.view_lines.Class.view_lines);

            const chrome_root = try doc.createElement(.div);
            try chrome_root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
                .pointer = .default,
            });
            chrome_root.setPointerEvents(false);
            _ = try overflow_guard.appendChild(chrome_root);
            self.root_node = root;
            self.content_root = content_root;
            self.block_nodes.clearRetainingCapacity();
            self.chrome_root = chrome_root;
            // Upstream document order: content widgets paint above the line
            // layer but below the gutter/scrollbar/overlay chrome, and the
            // block-decoration outline paints after overlay widgets. The zone
            // layer paints below the line layer like upstream; explicit zone
            // hit testing keeps its widgets clickable.
            self.content_widgets_root = try appendChromePartRoot(doc, chrome_root);
            self.zone_margin_root = try appendChromePartRoot(doc, chrome_root);
            self.gutter_root = try appendChromePartRoot(doc, chrome_root);
            self.status_root = try appendChromePartRoot(doc, chrome_root);
            self.scrollbar_root = try appendChromePartRoot(doc, chrome_root);
            self.overlay_widgets_root = try appendChromePartRoot(doc, chrome_root);
            try self.overlay_widgets_root.?.addClass(editor_css.overlay_widgets.Class.overlay_widgets);
            const block_root = try doc.createElement(.div);
            try block_root.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = 0 },
                .top = .{ .cells = 0 },
                .width = .{ .percent = 100 },
                .height = .{ .percent = 100 },
            });
            try block_root.addClass(editor_css.block_decorations.Class.block_decorations_container);
            block_root.setPointerEvents(false);
            _ = try chrome_root.appendChild(block_root);
            self.block_root = block_root;
            self.overflowing_content_widgets_root = try appendOverflowPartRoot(doc, root);
            self.overflowing_overlay_widgets_root = try appendOverflowPartRoot(doc, root);
            self.applyTopInset();
            self.document_ready = true;
            self.needs_full_box_rebuild = true;
            self.terminal_view_host.viewRef().getViewLines().setDomHost(
                doc,
                self.line_scroll.contentNode(),
                self,
                viewLineDisposed,
            );
        }
        // Retained chrome: each part updates its own stable container below
        // instead of clearing the whole chrome root every frame.
        self.cursor_row = null;
        self.cursor_col = 0;

        const cols = self.editor.screen_width;
        const rows = self.editor.screen_height;
        const scrollbar_width = if (self.scrollbar_width > 0 and
            cols > editor.gutterWidth() + self.scrollbar_width)
            self.scrollbar_width
        else
            0;
        self.scrollbar_width = scrollbar_width;
        const gutter = @min(editor.gutterWidth(), cols -| scrollbar_width);
        const text_width = @max(@as(usize, 1), cols -| gutter -| scrollbar_width);
        const text_right = @min(cols, gutter + text_width);
        const total = editor.viewLineCount();
        const top = editor.topViewLine();
        const tab_size = editor.tabSize();

        if (top <= total) {
            try self.terminal_view_host.renderViewport();
        }
        // ViewLines measures content width during renderText, which can
        // reserve or release the horizontal scrollbar row in ViewLayout.
        const text_height = editor.textHeight();
        const scroll_left = try self.syncLineScroll(gutter, text_width, text_height);
        const content_scroll_width = @max(
            text_width,
            @as(usize, @intFromFloat(editor.viewLayout().getScrollWidth())),
        );

        var guide_specs = std.array_list.Managed(GuideSpec).init(self.allocator);
        defer guide_specs.deinit();

        if (top <= total) {
            // The ported `IndentGuidesOverlay` has already merged indent
            // guides, the active indentation scope and bracket-pair guides in
            // upstream order. The terminal compositor only owns the cell
            // mapping: a guide is painted in a leading-whitespace cell of a
            // model line's first row; wrapped continuation rows are skipped.
            const guides_overlay = self.terminal_view_host.indentGuides();
            const end_view_line = @min(total, editor.visibleViewRange().endLineNumber -| 1);
            var view_line = top;
            while (view_line <= end_view_line) : (view_line += 1) {
                if (editor.view_lines.getOutputLineIndex(view_line) != 0) continue;
                const line_guides = guides_overlay.renderedLine(view_line) orelse continue;
                const row = editor.visibleRowOfViewLine(view_line) orelse continue;
                const model_line = editor.modelLineNumber(view_line);
                var content = try editor.model.getLineContent(model_line);
                defer content.deinit();
                const indent_width = computeIndentLevel(content.items, tab_size);
                for (line_guides) |guide| {
                    // Horizontal guide segments need a multi-cell horizontal
                    // line; the terminal guide layer only paints verticals.
                    if (guide.horizontalLine != null) continue;
                    if (guide.visibleColumn < 0) continue;
                    const column: usize = @intCast(guide.visibleColumn - 1);
                    // Guides are sorted by visible column; upstream stops at
                    // the scroll/content width instead of testing every one.
                    if (column >= text_width) break;
                    if (indent_width) |width| if (column >= width) break;
                    const level = guideLevel(guide.className);
                    const active = std.mem.indexOf(u8, guide.className, "indent-active") != null;
                    const guide_color = if (std.mem.startsWith(u8, guide.className, "core-guide-indent"))
                        rgbOf(if (active) self.indentGuideColors(level).active else self.indentGuideColors(level).inactive)
                    else
                        rgbOf(self.bracketGuideColors(level, active) orelse continue);
                    try guide_specs.append(.{
                        .row = row,
                        .col = column,
                        .color = guide_color,
                    });
                }
            }
        }

        // Rulers are vertical column guides in the browser. The terminal
        // paints the same column through the guide layer only where a text
        // glyph does not occupy the cell.
        const ruler_columns = try rulers_mod.columns(
            self.allocator,
            self.terminal_view_host.options.get(.rulers),
            content_scroll_width,
        );
        defer self.allocator.free(ruler_columns);
        if (ruler_columns.len > 0) {
            const ruler_color = themedColor(self.theme_colors, "editorRuler.foreground", .{ 90, 90, 90 });
            for (ruler_columns) |column| {
                var ruler_row: usize = 0;
                while (ruler_row < text_height) : (ruler_row += 1) {
                    const view_line = editor.viewLineAtViewportRow(ruler_row) orelse continue;
                    if (self.terminal_view_host.getRenderedLine(view_line)) |rendered| {
                        if (renderedCellOccupied(&rendered.rendered, column)) continue;
                    }
                    try guide_specs.append(.{
                        .row = ruler_row,
                        .col = column,
                        .color = rgbOf(ruler_color),
                    });
                }
            }
        }

        _ = self.content_root orelse return error.DocumentRootMissing;
        const block_root = self.block_root orelse return error.DocumentRootMissing;
        const gutter_root = self.gutter_root orelse return error.DocumentRootMissing;
        const scrollbar_root = self.scrollbar_root orelse return error.DocumentRootMissing;
        const overlay_widgets_root = self.overlay_widgets_root orelse return error.DocumentRootMissing;
        const content_widgets_root = self.content_widgets_root orelse return error.DocumentRootMissing;
        const status_root = self.status_root orelse return error.DocumentRootMissing;
        // A full box solve rebuilds every box from the DOM; only incremental
        // frames need the explicit retained-part operations.
        var chrome_host = editorBrowser.RetainedViewPartHost{
            .tree = tree,
            .doc = doc,
        };
        const chrome_host_ptr: ?*editorBrowser.RetainedViewPartHost =
            if (self.needs_full_box_rebuild) null else &chrome_host;
        const cursor = editor.viewCursorPosition();
        self.cursor_row = null;
        for (self.terminal_view_host.getCursorRenderData()) |data| {
            if (data.plurality == .multi_secondary) continue;
            self.cursor_visible = data.visible;
            self.cursor_shape = cursorShapeOf(data.style);
            self.cursor_blinking = self.terminal_view_host.cursorShouldBlink();
            if (editor.visibleRowOfViewLine(data.position.lineNumber)) |cursor_row| {
                if (data.left >= scroll_left and data.left < scroll_left + text_width) {
                    self.cursor_row = cursor_row;
                    self.cursor_col = gutter + (data.left - scroll_left);
                }
            }
            break;
        }

        var paint_guides = std.array_list.Managed(TerminalViewHost.PaintGuide).init(self.allocator);
        defer paint_guides.deinit();
        for (guide_specs.items) |spec| {
            try paint_guides.append(.{ .row = spec.row, .column = spec.col, .color = spec.color });
        }

        // Whole-line diff/quick-diff backgrounds are cell colors because the
        // terminal has no CSS. The ported `DecorationsOverlay` supplies the
        // class list per visible view line.
        const line_backgrounds = try self.allocator.alloc(?ui.Color, text_height);
        defer self.allocator.free(line_backgrounds);
        @memset(line_backgrounds, null);
        if (top <= total) {
            if (text_height > 0 and scroll_decoration.isVisible(top, self.terminal_view_host.options.get(.scrollbar).use_shadows)) {
                line_backgrounds[0] = scroll_decoration.shadowColor(
                    themedColor(self.theme_colors, "scrollbar.shadow", .{ 0, 0, 0 }),
                );
            }
            const end_view_line = @min(total, editor.visibleViewRange().endLineNumber -| 1);
            var view_line = top;
            while (view_line <= end_view_line) : (view_line += 1) {
                if (lineBackground(self.terminal_view_host.decorationsForLine(view_line), self.theme_colors)) |background| {
                    if (editor.visibleRowOfViewLine(view_line)) |row| line_backgrounds[row] = background;
                }
            }
        }

        try self.paintBlocks(doc, block_root, chrome_host_ptr, gutter, text_width, text_height);
        try self.terminal_view_host.paintViewport(.{
            .doc = doc,
            .root = self.line_scroll.contentNode(),
            .left_cells = 0,
            .width_cells = content_scroll_width,
            .top_row = 0,
            .guides = paint_guides.items,
            .top = top,
            .text_width = text_width,
            .cursor = cursor,
            .style_fn = .{ .context = self, .apply = paintStyleThunk },
            .decoration_bits_fn = decorationBits,
            .line_backgrounds = line_backgrounds,
            .selected_flag = CellFlag.selected,
            .secondary_cursor_flag = CellFlag.secondary_cursor,
            .background_color = self.currentLineBackground(),
            .current_line_border = if (self.renderSurface().cellBorders() and self.theme_colors != null and self.theme_colors.?.hasColor("editor.lineHighlightBorder"))
                self.theme_colors.?.color("editor.lineHighlightBorder", .{ 0, 122, 204 })
            else
                null,
            .base_background = themedColor(self.theme_colors, "editor.background", .{ 30, 30, 30 }),
            .ellipsis_style = .{ .color = themedColor(self.theme_colors, "editor.foldPlaceholderForeground", continuation_color) },
        });

        try self.terminal_view_host.viewRef().renderDocumentParts(.{
            .doc = doc,
            .gutter_root = gutter_root,
            .zone_content_root = self.zone_content_root orelse return error.DocumentRootMissing,
            .zone_margin_root = self.zone_margin_root orelse return error.DocumentRootMissing,
            .scrollbar_root = scrollbar_root,
            .overlay_widgets_root = overlay_widgets_root,
            .content_widgets_root = content_widgets_root,
            .overflowing_content_widgets_root = self.overflowing_content_widgets_root,
            .overflowing_overlay_widgets_root = self.overflowing_overlay_widgets_root,
            .allow_overflow = self.terminal_view_host.options.get(.allowOverflow),
            .host = chrome_host_ptr,
            .margin_context = self.terminal_view_host.marginContext(),
            .cols = cols,
            .text_height = text_height,
            .text_right = text_right,
            .gutter = gutter,
            .tab_size = tab_size,
            .scroll_left = scroll_left,
            .scrollbar_width = self.scrollbar_width,
            .line_numbers = &self.terminal_view_host.line_numbers,
            .line_decorations = &self.terminal_view_host.line_decorations,
            .glyph_margin = self.terminal_view_host.glyphMargin(),
            .line_highlight = self.terminal_view_host.currentLineMargin(),
            .margin_decorations = self.terminal_view_host.marginDecorations(),
            .folding = self.terminal_view_host.foldingDecorations(),
        });
        try updateStatus(self, doc, chrome_host_ptr, status_root, rows, cols);
        self.perf.chrome_subtrees_added += chrome_host.ops.added;
        self.perf.chrome_subtrees_rebuilt += chrome_host.ops.rebuilt;
        self.perf.chrome_subtrees_translated += chrome_host.ops.translated;
        self.perf.chrome_subtrees_removed += chrome_host.ops.removed;
        if (chrome_host.ops.total() > 0) self.perf.chrome_rebuilds += 1;
        if (chrome_host.failed) self.needs_full_box_rebuild = true;
        try self.syncBoxes(doc);
        self.terminal_view_host.viewRef().onDidRender();
    }

    /// Brings the box tree/layout in step with the retained DOM. The view owns
    /// this invalidation (the box tree's automatic observer is off), mirroring
    /// WebKit's dirty-subtree model: new lines get a box, changed lines rebuild
    /// their children, moved lines translate, removed lines were dropped by
    /// `viewLineDisposed`.
    fn syncBoxes(self: *View, doc: *ui.Document) !void {
        const tree = self.renderSurface().box_tree;
        if (self.needs_full_box_rebuild) {
            if (self.mount != null) {
                tree.markFullRebuild();
            } else {
                try tree.rebuild(doc);
                try @import("ui").layout.layoutTree(tree, doc);
                tree.setAutoInvalidate(false);
            }
            self.needs_full_box_rebuild = false;
            self.perf.full_box_solves += 1;
            // The full solve already built every line box, including the ones
            // painted this frame; consume their dirty flags so the next refresh
            // does not rebuild them as if only their children had changed.
            const lines = self.terminal_view_host.viewRef().getViewLines();
            const start = lines.windowStart();
            const end = lines.windowEnd();
            if (start != 0) {
                var line_number = start;
                while (line_number <= end) : (line_number += 1) _ = lines.lineAt(line_number).takeChildrenDirty();
            }
            return;
        }

        self.perf.incremental_syncs += 1;
        // The retained chrome parts already applied their explicit box deltas
        // while rendering; only the windowed line pass remains here.

        const lines = self.terminal_view_host.viewRef().getViewLines();
        const start = lines.windowStart();
        const end = lines.windowEnd();
        if (start == 0 or end < start) return;

        var line_number = start;
        while (line_number <= end) : (line_number += 1) {
            const line = lines.lineAt(line_number);
            const node = line.dom_node orelse continue;
            const existing = tree.find(node);
            if (existing == null) {
                const added = (try tree.addSubtree(node)) orelse {
                    self.needs_full_box_rebuild = true;
                    return;
                };
                try @import("ui").layout.layoutSubtree(tree, doc, added);
                self.perf.line_added += 1;
            } else if (line.takeChildrenDirty()) {
                const box = try tree.rebuildSubtree(node) orelse {
                    self.needs_full_box_rebuild = true;
                    return;
                };
                // `rebuildSubtree` refreshes the element style and inherited
                // pointer itself; a zero-delta translate would repeat the
                // class cascade and walk the subtree for nothing.
                try @import("ui").layout.layoutSubtree(tree, doc, box);
                self.perf.line_rebuilt += 1;
            } else {
                const origin_y: f64 = @floatFromInt(self.top_inset_rows + if (self.mount) |mount| mount.y else 0);
                const dy = origin_y + line.paintedTop() - existing.?.rect.floatY();
                _ = tree.translateSubtree(node, ui.LayoutUnit.zero, ui.LayoutUnit.fromFloat(dy));
                self.perf.line_translated += 1;
            }
        }

        // Bound scratch allocations from incremental box changes. A
        // standalone view can also reclaim its private DOM arena.
        if (tree.arena.queryCapacity() > 32 * 1024 * 1024) {
            self.needs_full_box_rebuild = true;
        }
        if (self.mount == null and doc.arena.queryCapacity() > 64 * 1024 * 1024) {
            self.document_ready = false;
            self.needs_full_box_rebuild = true;
        }
    }

    /// Test/diagnostic access to the overview markers produced by the ported
    /// scrollbar part.
    fn appendOverviewMarkers(
        self: *View,
        markers: *std.array_list.Managed(decorationsOverviewRuler.Decoration),
    ) !void {
        const model = self.terminal_view_host.context.view_model;
        const ranges = try model.get_all_overview_ruler_decorations.?(model.context, self.allocator);
        defer self.allocator.free(ranges);
        for (ranges) |range| {
            var marker = range;
            if (range.theme_id) |id| {
                if (self.theme_colors) |colors| {
                    const resolved = colors.color(id, marker.color);
                    marker.color = .{ resolved.r, resolved.g, resolved.b };
                }
            }
            try markers.append(marker);
        }
    }
};

/// Two cells when there is room for them plus at least one text column. The
/// marker and thumb layers share these cells. Very narrow terminals keep their
/// text instead.
fn overviewRulerWidth(editor: *const Editor) usize {
    return Editor.overviewRulerWidthFor(editor.screen_width, editor.gutterWidth());
}

fn viewLineDisposed(context: *anyopaque, line: *ViewLine) void {
    const self: *View = @ptrCast(@alignCast(context));
    if (line.dom_node) |node| {
        const surface = self.renderSurface();
        surface.box_tree.removeSubtree(node);
        node.remove();
        line.dom_node = null;
    }
}

/// Keeps the editor's fallback status row as a stable node. Only the left and
/// right text nodes are re-pointed at the view's status buffers, and only when
/// the text signature changes; the row itself is never recreated per frame.
fn updateStatus(
    view: *View,
    doc: *ui.Document,
    host: ?*editorBrowser.RetainedViewPartHost,
    root: *ui.Node,
    rows: usize,
    cols: usize,
) !void {
    const active = rows > 0 and view.status_bar_visible and
        (view.status_left_len > 0 or view.status_right_len > 0);
    if (!active) {
        const bar = view.status_bar orelse return;
        if (bar.style().display != .none) {
            try bar.setStyleField(.display, .none);
            view.status_active = false;
            view.status_signature = 0;
            if (host) |retained| try retained.rebuildSubtree(root);
        }
        return;
    }

    const signature = statusSignature(view);
    if (view.status_bar == null) {
        try createStatusRow(view, doc, root, rows, cols);
        view.status_signature = signature;
        view.status_active = true;
        if (host) |retained| try retained.rebuildSubtree(root);
        return;
    }

    var changed = false;
    const bar = view.status_bar.?;
    if (!view.status_active) {
        try bar.setStyleField(.display, .block);
        view.status_active = true;
        changed = true;
    }
    if (view.status_row != rows - 1) {
        view.status_row = rows - 1;
        try bar.setStyleField(.top, .{ .cells = @floatFromInt(view.status_row) });
        changed = true;
    }
    if (view.status_signature != signature) {
        try view.status_left_text.?.setTextContent(view.status_left[0..view.status_left_len]);
        try view.status_right_text.?.setTextContent(view.status_right[0..view.status_right_len]);
        view.status_signature = signature;
        changed = true;
    }
    if (view.status_right_box) |right_box| {
        const left = cols -| view.status_right_len;
        const current_left = if (right_box.style().left) |dimension| dimension.cells else null;
        if (current_left != @as(f32, @floatFromInt(left))) {
            try right_box.setStyleField(.left, .{ .cells = @floatFromInt(left) });
            changed = true;
        }
    }
    if (changed) {
        if (host) |retained| try retained.rebuildSubtree(root);
    }
}

fn createStatusRow(view: *View, doc: *ui.Document, root: *ui.Node, rows: usize, cols: usize) !void {
    view.status_row = rows - 1;
    const bar = try doc.createElement(.div);
    try bar.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = @floatFromInt(view.status_row) },
        .width = .{ .percent = 100 },
        .height = .{ .cells = 1 },
        .white_space = .pre,
        .overflow = .hidden,
        .reverse = true,
    });

    const left = try doc.createText(view.status_left[0..view.status_left_len]);
    _ = try bar.appendChild(left);
    view.status_left_text = left;

    const right_box = try doc.createElement(.div);
    try right_box.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(cols -| view.status_right_len) },
        .top = .{ .cells = 0 },
        .white_space = .pre,
    });
    const right = try doc.createText(view.status_right[0..view.status_right_len]);
    _ = try right_box.appendChild(right);
    _ = try bar.appendChild(right_box);
    view.status_right_box = right_box;
    view.status_right_text = right;

    _ = try root.appendChild(bar);
    view.status_bar = bar;
}

fn statusSignature(view: *const View) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&view.status_left_len));
    hasher.update(view.status_left[0..view.status_left_len]);
    hasher.update(std.mem.asBytes(&view.status_right_len));
    hasher.update(view.status_right[0..view.status_right_len]);
    return hasher.final();
}

/// Creates one stable chrome part container: a full-viewport, hit-test
/// transparent wrapper. Children keep their own pointer-events, so a click on
/// the text still reaches the content lines painted underneath.
fn appendChromePartRoot(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const node = try doc.createElement(.div);
    try node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
    });
    node.setPointerEvents(false);
    _ = try parent.appendChild(node);
    return node;
}

/// Overflow host outside the editor guard; a widget may paint past the
/// editor's clipped document while still using editor-relative coordinates.
fn appendOverflowPartRoot(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const node = try doc.createElement(.div);
    try node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = 0 },
        .top = .{ .cells = 0 },
        .width = .{ .percent = 100 },
        .height = .{ .percent = 100 },
        .overflow = .visible,
    });
    node.setPointerEvents(false);
    _ = try parent.appendChild(node);
    return node;
}

/// Terminal paint adapter for one rendered part and its cell flags. The
/// context is the owning `View`, so the theme palette reaches the flag styles.
const BracketFallbackPalette = struct {
    levels: [3][3]u8,
    unexpected: [3]u8,
};

const GuideColors = struct {
    inactive: ui.Color,
    active: ui.Color,
};

fn bracketFallbackPalette(palette: ?*const theme_colors_mod.ThemeColors) BracketFallbackPalette {
    const theme_type = if (palette) |p| p.theme.theme_type else .DARK;
    return switch (theme_type) {
        .DARK => .{ .levels = dark_bracket_highlight_colors, .unexpected = dark_unexpected_bracket_color },
        .LIGHT => .{ .levels = light_bracket_highlight_colors, .unexpected = light_unexpected_bracket_color },
        .HIGH_CONTRAST_DARK => .{ .levels = hc_dark_bracket_highlight_colors, .unexpected = hc_dark_unexpected_bracket_color },
        .HIGH_CONTRAST_LIGHT => .{ .levels = light_bracket_highlight_colors, .unexpected = hc_light_unexpected_bracket_color },
    };
}

fn bracketHighlightingLevel(class_name: []const u8) ?usize {
    const prefix = "bracket-highlighting-";
    if (!std.mem.startsWith(u8, class_name, prefix)) return null;
    const digits = class_name[prefix.len..];
    if (digits.len == 0) return null;
    return std.fmt.parseInt(usize, digits, 10) catch null;
}

/// Terminal replacement for the CSS rules registered by the upstream
/// colorization provider: the class name chooses a foreground color. Flags
/// are applied first because their terminal styles also set a foreground
/// (an adaptation), whereas upstream foreground comes from the colorization
/// class and the decoration only contributes background/border.
fn applyBracketHighlightPaint(style: *ui.style.PaintStyle, classes: []const u8, view: *const View) void {
    var iterator = std.mem.splitScalar(u8, classes, ' ');
    while (iterator.next()) |class_name| {
        if (std.mem.eql(u8, class_name, "ghost-text-decoration")) {
            style.color = view.ghost_text.foreground;
            style.background = view.ghost_text.background;
            style.italic = true;
            return;
        }
        if (std.mem.eql(u8, class_name, "ghost-text-hidden")) {
            style.color = if (view.theme_colors) |palette| palette.background else .{ .r = 30, .g = 30, .b = 30 };
            style.background = null;
            return;
        }
        if (std.mem.eql(u8, class_name, "inline-completion-text-to-replace")) {
            style.underline = true;
            return;
        }
        if (std.mem.eql(u8, class_name, "selection-anchor")) {
            style.background = if (view.theme_colors) |palette| palette.color("selectionAnchor.background", .{ 0, 122, 204 }) else .{ .r = 0, .g = 122, .b = 204 };
            return;
        }
        if (std.mem.eql(u8, class_name, "unexpected-closing-bracket")) {
            style.color = view.unexpected_bracket_color;
            return;
        }
        if (bracketHighlightingLevel(class_name)) |level| {
            if (view.bracket_highlight_color_count > 0) {
                style.color = view.bracket_highlight_colors[level % view.bracket_highlight_color_count];
            }
            return;
        }
    }
}

fn paintStyleThunk(
    context: ?*anyopaque,
    part: line_renderer.RenderedPart,
    flag: u32,
) anyerror!*const ui.style.PaintStyle {
    const view: *View = @ptrCast(@alignCast(context orelse return &default_paint_style));
    return view.paintStyleForPart(part, flag);
}

fn marginTheme(palette: ?*const theme_colors_mod.ThemeColors) margin_mod.Theme {
    const line_number = themedColor(palette, "editorLineNumber.foreground", .{ 110, 110, 110 });
    const background = if (palette) |colors| colors.background else color(.{ 30, 30, 30 });
    const dimmed_fallback = [3]u8{
        @intFromFloat(@round(@as(f32, @floatFromInt(line_number.r)) * 0.4 + @as(f32, @floatFromInt(background.r)) * 0.6)),
        @intFromFloat(@round(@as(f32, @floatFromInt(line_number.g)) * 0.4 + @as(f32, @floatFromInt(background.g)) * 0.6)),
        @intFromFloat(@round(@as(f32, @floatFromInt(line_number.b)) * 0.4 + @as(f32, @floatFromInt(background.b)) * 0.6)),
    };
    return .{
        .icons = if (palette) |colors| colors.icons else null,
        .line_number = line_number,
        .line_number_active = themedColor(palette, "editorLineNumber.activeForeground", .{ 204, 204, 204 }),
        .line_number_dimmed = themedColor(palette, "editorLineNumber.dimmedForeground", dimmed_fallback),
        .gutter_background = if (palette) |colors| colors.colorOr("editorGutter.background", background) else background,
        .continuation = themedColor(palette, "editorLineNumber.foreground", .{ 90, 90, 90 }),
        .filler = themedColor(palette, "editorLineNumber.foreground", .{ 70, 70, 70 }),
        .folding_control = themedColor(palette, "editorGutter.foldingControlForeground", .{ 110, 110, 110 }),
        .current_line_background = themedColor(palette, "editor.lineHighlightBackground", .{ 40, 40, 40 }),
        .diff_inserted_background = if (palette) |colors| @import("../vs/editor/common/editorTheme.zig").optionalColor(colors.interface(), "diffEditorGutter.insertedLineBackground") else null,
        .added_primary = themedColor(palette, "editorGutter.addedBackground", .{ 72, 126, 2 }),
        .modified_primary = themedColor(palette, "editorGutter.modifiedBackground", .{ 137, 85, 3 }),
        .diff_removed_background = if (palette) |colors| @import("../vs/editor/common/editorTheme.zig").optionalColor(colors.interface(), "diffEditorGutter.removedLineBackground") else null,
        .deleted_primary = themedColor(palette, "editorGutter.deletedBackground", .{ 173, 7, 7 }),
        .added_secondary = themedColor(palette, "editorGutter.addedBackground", .{ 47, 75, 6 }),
        .modified_secondary = themedColor(palette, "editorGutter.modifiedBackground", .{ 84, 54, 6 }),
        .deleted_secondary = themedColor(palette, "editorGutter.deletedBackground", .{ 98, 11, 11 }),
    };
}

fn themedColor(palette: ?*const theme_colors_mod.ThemeColors, id: []const u8, fallback: [3]u8) ui.Color {
    const colors = palette orelse return color(fallback);
    return colors.color(id, fallback);
}

/// Upstream overview cursor ticks use 0.7 alpha over the editor background.
fn overviewCursorColor(palette: ?*const theme_colors_mod.ThemeColors, id: []const u8, fallback: [3]u8) [3]u8 {
    const colors = palette orelse return fallback;
    const cursor = colors.color(id, fallback);
    const background = colors.background;
    const alpha = 0.7;
    return [3]u8{
        @intFromFloat(@round(@as(f32, @floatFromInt(cursor.r)) * alpha + @as(f32, @floatFromInt(background.r)) * (1 - alpha))),
        @intFromFloat(@round(@as(f32, @floatFromInt(cursor.g)) * alpha + @as(f32, @floatFromInt(background.g)) * (1 - alpha))),
        @intFromFloat(@round(@as(f32, @floatFromInt(cursor.b)) * alpha + @as(f32, @floatFromInt(background.b)) * (1 - alpha))),
    };
}

/// Per-theme-type selection literals. High-contrast themes carry a foreground:
/// upstream paints them with `editor.selectionForeground` (the
/// `inline-selected-text` rule) instead of lowering the text contrast.
const SelectionFallback = struct {
    background: [3]u8,
    foreground: ?[3]u8 = null,
};

fn selectionFallback(theme_type: theme_mod.ColorScheme) SelectionFallback {
    return switch (theme_type) {
        .DARK => .{ .background = selection_background_dark },
        .LIGHT => .{ .background = selection_background_light },
        .HIGH_CONTRAST_DARK => .{
            .background = selection_background_hc_dark,
            .foreground = selection_foreground_hc_dark,
        },
        .HIGH_CONTRAST_LIGHT => .{
            .background = selection_background_hc_light,
            .foreground = selection_foreground_hc_light,
        },
    };
}

/// Terminal replacement for the browser's selection layer
/// (`SelectionsOverlay` + `selections.css`). Upstream paints the selection as a
/// translucent background below the text, so the glyphs keep their syntax
/// colors. A cell has one glyph and no alpha channel, so the selection becomes
/// an explicit background and the covered glyph is composited toward it; high
/// contrast themes use the opaque `editor.selectionForeground`, mirroring the
/// `inline-selected-text` CSS rule. Never sets `reverse`: the terminal
/// inverse-video attribute is what made guide cells drop out of the band and
/// look black.
fn applySelectionPaint(style: *ui.style.PaintStyle, palette: ?*const theme_colors_mod.ThemeColors, focused: bool) void {
    const theme_type = if (palette) |colors| colors.theme.theme_type else .DARK;
    const fallback = selectionFallback(theme_type);
    const active_background = themedColor(palette, "editor.selectionBackground", fallback.background);
    const background = if (focused)
        active_background
    else if (palette) |colors|
        // Upstream falls back to the active selection color when the theme
        // does not define an inactive one.
        colors.colorOr("editor.inactiveSelectionBackground", active_background)
    else
        active_background;
    style.background = background;

    if (fallback.foreground) |foreground| {
        style.color = themedColor(palette, "editor.selectionForeground", foreground);
        return;
    }
    const text = style.color orelse (if (palette) |colors| colors.foreground else color(default_text_color));
    style.color = fadeOver(text, selection_text_alpha, background);
}

/// Paints a decoration background over the color already underneath it.
/// Upstream stacks each decoration `<div>` over the selection and the other
/// overlays. A cell has one background, so a translucent authored color (for
/// example `editor.wordHighlightBackground`) is composited over the selection
/// here. An opaque color cannot blend: it would erase the selection, so the
/// selection keeps the cell and this returns false so the caller also skips
/// the decoration's foreground. Without a palette there is no alpha to
/// resolve; the opaque fallback likewise leaves a selected cell alone.
fn setDecorationBackground(
    style: *ui.style.PaintStyle,
    palette: ?*const theme_colors_mod.ThemeColors,
    id: []const u8,
    fallback: [3]u8,
    selection_under: bool,
) bool {
    const colors = palette orelse {
        if (selection_under) return false;
        style.background = color(fallback);
        return true;
    };
    if (selection_under) {
        const raw = colors.rawColor(id) orelse return false;
        if (raw.a >= 0.999) return false;
        style.background = colors.colorOver(id, fallback, style.background orelse colors.background);
        return true;
    }
    style.background = colors.colorOver(id, fallback, style.background orelse colors.background);
    return true;
}

fn applyFlagPaint(style: *ui.style.PaintStyle, flag: u32, palette: ?*const theme_colors_mod.ThemeColors, focused: bool) void {
    // The browser adds `SelectionsOverlay` before `DecorationsOverlay`, so the
    // selection paints first and every decoration background is stacked over
    // it. A cell has one background, so translucent decoration colors
    // composite with the selection instead of hiding it.
    const selection_under = flag & CellFlag.selected != 0;
    if (selection_under) applySelectionPaint(style, palette, focused);
    if (flag & CellFlag.search_range_highlight != 0) {
        _ = setDecorationBackground(style, palette, "editor.rangeHighlightBackground", search_range_highlight_background, selection_under);
    }
    if (flag & CellFlag.symbol_highlight != 0) {
        _ = setDecorationBackground(style, palette, "editor.symbolHighlightBackground", find_match_background, selection_under);
    }
    if (flag & CellFlag.word_highlight_text != 0) {
        _ = setDecorationBackground(style, palette, "editor.wordHighlightTextBackground", word_highlight_background, selection_under);
    } else if (flag & CellFlag.word_highlight != 0) {
        _ = setDecorationBackground(style, palette, "editor.wordHighlightBackground", word_highlight_background, selection_under);
    } else if (flag & CellFlag.word_highlight_strong != 0) {
        _ = setDecorationBackground(style, palette, "editor.wordHighlightStrongBackground", word_highlight_strong_background, selection_under);
    }
    if (flag & CellFlag.hover_highlight != 0) {
        _ = setDecorationBackground(style, palette, "editor.hoverHighlightBackground", hover_highlight_background, selection_under);
    }
    if (flag & CellFlag.bracket_match != 0) {
        _ = setDecorationBackground(style, palette, "editorBracketMatch.background", bracket_match_background, selection_under);
        // Upstream paints the bracket glyph with `foreground` and the box with
        // `border`; the terminal keeps the glyph color and approximates the
        // box with an underline in the border color.
        style.color = themedColor(palette, "editorBracketMatch.foreground", bracket_match_foreground);
        style.underline = true;
    }
    if (flag & CellFlag.quickfix_highlight != 0) {
        _ = setDecorationBackground(style, palette, "editor.findMatchHighlightBackground", find_match_background, selection_under);
    }
    if (flag & CellFlag.current_find_match != 0) {
        // An opaque match color over a selection would hide the selection; in
        // that case the selection's own foreground stays too.
        if (setDecorationBackground(style, palette, "editor.findMatchBackground", current_find_match_background, selection_under)) {
            style.color = themedColor(palette, "editor.findMatchForeground", current_find_match_foreground);
            // Upstream draws a 2px border around the current match. Cells have
            // no separate underline-color channel, so the themed border becomes
            // an underline in its color (documented cell substitution).
            if (palette) |colors| if (colors.hasColor("editor.findMatchBorder")) {
                style.color = colors.color("editor.findMatchBorder", current_find_match_foreground);
                style.underline = true;
            };
        }
    } else if (flag & CellFlag.find_match != 0) {
        _ = setDecorationBackground(style, palette, "editor.findMatchHighlightBackground", find_match_background, selection_under);
    } else if (flag & CellFlag.search_editor_match != 0) {
        _ = setDecorationBackground(style, palette, "searchEditor.findMatchBackground", .{ 63, 56, 24 }, selection_under);
    } else if (flag & CellFlag.find_scope != 0) {
        _ = setDecorationBackground(style, palette, "editor.findRangeHighlightBackground", find_scope_background, selection_under);
    }
    // The snippet border ids have no cell-border plane on this paint path;
    // underline the tabstop text in the border color as the documented cell
    // substitution (same approximation as in-place replace).
    if (flag & CellFlag.snippet_placeholder != 0) {
        _ = setDecorationBackground(style, palette, "editor.snippetTabstopHighlightBackground", snippet_placeholder_background, selection_under);
        style.color = themedColor(palette, "editor.snippetTabstopHighlightBorder", .{ 92, 107, 133 });
        style.underline = true;
    } else if (flag & CellFlag.finish_snippet_placeholder != 0) {
        _ = setDecorationBackground(style, palette, "editor.snippetFinalTabstopHighlightBackground", finish_snippet_placeholder_background, selection_under);
        style.color = themedColor(palette, "editor.snippetFinalTabstopHighlightBorder", .{ 122, 102, 68 });
        style.underline = true;
    }
    if (flag & CellFlag.value_set_replacement != 0) {
        style.color = themedColor(palette, "editorBracketMatch.border", bracket_match_foreground);
        style.underline = true;
    }
    if (flag & CellFlag.diagnostic_error != 0) {
        style.color = themedColor(palette, "editorError.foreground", diagnostic_error_color);
        style.underline = true;
        style.underline_style = .curly;
    } else if (flag & CellFlag.diagnostic_warning != 0) {
        style.color = themedColor(palette, "editorWarning.foreground", diagnostic_warning_color);
        style.underline = true;
        style.underline_style = .curly;
    } else if (flag & CellFlag.diagnostic_info != 0) {
        style.color = themedColor(palette, "editorInfo.foreground", diagnostic_info_color);
        style.underline = true;
        style.underline_style = .curly;
    } else if (flag & CellFlag.diagnostic_hint != 0) {
        style.color = themedColor(palette, "editorHint.foreground", diagnostic_hint_color);
        style.underline = true;
        style.underline_style = .dotted;
    }
    if (flag & CellFlag.diagnostic_unnecessary != 0) {
        style.dim = true;
        style.underline = true;
        style.underline_style = .dashed;
    }
    if (flag & CellFlag.diagnostic_inline_unnecessary != 0) style.dim = true;
    if (flag & CellFlag.diagnostic_deprecated != 0) style.strikethrough = true;
    if (flag & CellFlag.inline_deleted_text != 0) {
        _ = setDecorationBackground(style, palette, "diffEditor.removedTextBackground", diff_delete_char_background, selection_under);
        style.strikethrough = true;
    } else if (flag & CellFlag.char_insert != 0) {
        _ = setDecorationBackground(style, palette, "diffEditor.insertedTextBackground", diff_insert_char_background, selection_under);
    } else if (flag & CellFlag.char_delete != 0) {
        _ = setDecorationBackground(style, palette, "diffEditor.removedTextBackground", diff_delete_char_background, selection_under);
    }
    if (flag & CellFlag.diff_deleted_selection != 0) applySelectionPaint(style, palette, focused);
    if (flag & CellFlag.selection_flash != 0) {
        const colors = theme_colors_mod.ThemeColors.flashColors(palette);
        style.background = colors.background;
        style.color = colors.foreground;
        if (flag & CellFlag.secondary_cursor != 0) {
            // The terminal has one background per cell. Keep the secondary
            // caret visible over the flash until its block paint returns.
            style.underline = true;
            style.reverse = false;
        }
    } else if (flag & CellFlag.secondary_cursor != 0) {
        // The primary caret is the hardware block in the terminal cursor
        // color. Secondary blocks must read as the same caret family: use the
        // same cursor foreground and glyph color, dimming the block over the
        // editor background since cells carry no alpha.
        const editor_background = if (palette) |colors| colors.background else color(cursor_background_fallback);
        const cursor = if (palette) |colors|
            colors.colorOr("editorMultiCursor.secondary.foreground", colors.color("editorCursor.foreground", cursor_foreground_fallback))
        else
            color(cursor_foreground_fallback);
        style.background = fadeOver(cursor, secondary_cursor_dim_alpha, editor_background);
        style.color = if (palette) |colors|
            colors.colorOr("editorMultiCursor.secondary.background", colors.colorOr("editorCursor.background", editor_background))
        else
            color(cursor_background_fallback);
        style.reverse = false;
    }
}

/// Whether a rendered line's cell column is occupied by a non-whitespace glyph.
/// Uses the cell-width mapping instead of indexing UTF-8 bytes (R10).
fn renderedCellOccupied(rendered: *const @import("../vs/editor/common/viewLayout/viewLineRenderer.zig").RenderedLine, cell: usize) bool {
    var column: usize = 0;
    for (rendered.parts) |part| {
        var view = std.unicode.Utf8View.init(part.text) catch continue;
        var iterator = view.iterator();
        while (iterator.nextCodepoint()) |cp| {
            const width = ui.dom.defaultMeasureWidth(cp);
            if (cell >= column and cell < column + width) {
                return cp != ' ' and cp != '\t';
            }
            column += width;
        }
    }
    return false;
}

fn cursorShapeOf(style: editor_options.TextEditorCursorStyle) ui.screen.CursorShape {
    return switch (style) {
        .Line, .LineThin => .bar,
        .Block, .BlockOutline => .block,
        .Underline, .UnderlineThin => .underline,
    };
}

fn paintOfPart(part: line_renderer.RenderedPart) ui.style.PaintStyle {
    var paint = ui.style.PaintStyle{
        .bold = part.bold,
        .italic = part.italic,
        .underline = part.underline,
        .strikethrough = part.strikethrough,
    };
    if (colorForToken(part.foreground)) |rgb| {
        paint.color = color(rgb);
    }
    return paint;
}

/// Token color lookup for the terminal view. The fallback palette keeps the
/// standalone view and tests readable before a theme is installed; the real
/// colors come from the active `TokenTheme` color map.
fn colorForToken(foreground: u9) ?[3]u8 {
    if (tokenization.TokenizationRegistry.instance.getColorForToken(foreground)) |c| {
        return .{ c.r, c.g, c.b };
    }
    return switch (foreground) {
        5 => .{ 106, 153, 85 },
        6 => .{ 206, 145, 120 },
        7 => .{ 209, 105, 105 },
        8 => .{ 197, 134, 192 },
        9 => .{ 181, 206, 168 },
        10 => .{ 220, 220, 170 },
        11 => .{ 78, 201, 176 },
        12 => .{ 156, 220, 254 },
        else => null,
    };
}

/// Maps a whole-line decoration class list to a terminal row background.
/// Later classes win, matching the ascending zIndex/class sort of the ported
/// `DecorationsOverlay`.
fn lineBackground(decorations: []const @import("../vs/editor/browser/viewParts/decorations/decorations.zig").LineDecoration, palette: ?*const theme_colors_mod.ThemeColors) ?ui.Color {
    var result: ?ui.Color = null;
    var char_background: ?ui.Color = null;
    for (decorations) |decoration| {
        if (!decoration.whole_line) continue;
        var iterator = std.mem.tokenizeScalar(u8, decoration.class_name, ' ');
        while (iterator.next()) |class_name| {
            if (std.mem.eql(u8, class_name, "line-insert")) {
                result = themedColor(palette, "diffEditor.insertedLineBackground", diff_insert_line_background);
            } else if (std.mem.eql(u8, class_name, "line-delete")) {
                result = themedColor(palette, "diffEditor.removedLineBackground", diff_delete_line_background);
            } else if (std.mem.eql(u8, class_name, "char-insert")) {
                char_background = themedColor(palette, "diffEditor.insertedTextBackground", diff_insert_char_background);
            } else if (std.mem.eql(u8, class_name, "char-delete")) {
                char_background = themedColor(palette, "diffEditor.removedTextBackground", diff_delete_char_background);
            } else if (std.mem.eql(u8, class_name, "diff-filler")) {
                result = themedColor(palette, "diffEditor.diagonalFill", diff_filler_background);
            } else if (std.mem.eql(u8, class_name, "diff-unchanged-lines")) {
                const base = if (palette) |colors| colors.background else color(.{ 30, 30, 30 });
                const fallback: [3]u8 = .{
                    @intFromFloat(@round(@as(f32, @floatFromInt(base.r)) * 0.84 + 116.0 * 0.16)),
                    @intFromFloat(@round(@as(f32, @floatFromInt(base.g)) * 0.84 + 116.0 * 0.16)),
                    @intFromFloat(@round(@as(f32, @floatFromInt(base.b)) * 0.84 + 116.0 * 0.16)),
                };
                result = themedColor(palette, "diffEditor.unchangedCodeBackground", fallback);
            } else if (std.mem.eql(u8, class_name, "folded-background")) {
                // Upstream `editor.foldBackground` defaults to the selection
                // color at 30% over the editor background.
                const selection = themedColor(palette, "editor.selectionBackground", selection_background_dark);
                const background = if (palette) |colors| colors.background else color(.{ 30, 30, 30 });
                result = .{
                    .r = @intFromFloat(@round(@as(f32, @floatFromInt(selection.r)) * 0.3 + @as(f32, @floatFromInt(background.r)) * 0.7)),
                    .g = @intFromFloat(@round(@as(f32, @floatFromInt(selection.g)) * 0.3 + @as(f32, @floatFromInt(background.g)) * 0.7)),
                    .b = @intFromFloat(@round(@as(f32, @floatFromInt(selection.b)) * 0.3 + @as(f32, @floatFromInt(background.b)) * 0.7)),
                };
                if (palette) |colors| result = colors.colorOr("editor.foldBackground", result.?);
            }
        }
    }
    // Whole-line character decoration overlays the line tint in the browser.
    // Cells cannot blend two backgrounds; use the resolved character tint.
    return if (char_background) |background| background else result;
}

/// Parses the normalizer's merged class-name string (`"c1 c2"`) into cell
/// flags. Unknown classes are ignored; they have no terminal paint rule.
fn decorationBits(classes: []const u8) u32 {
    var bits: u32 = 0;
    var iterator = std.mem.splitScalar(u8, classes, ' ');
    while (iterator.next()) |class_name| {
        if (decorationBit(class_name)) |bit| bits |= bit;
    }
    return bits;
}

fn decorationBit(class_name: []const u8) ?u32 {
    if (std.mem.eql(u8, class_name, "findMatch") or std.mem.eql(u8, class_name, "findMatchInline")) return CellFlag.find_match;
    if (std.mem.eql(u8, class_name, "currentFindMatch") or std.mem.eql(u8, class_name, "currentFindMatchInline")) return CellFlag.current_find_match;
    if (std.mem.eql(u8, class_name, "findScope")) return CellFlag.find_scope;
    if (std.mem.eql(u8, class_name, "searchEditorFindMatch")) return CellFlag.search_editor_match;
    if (std.mem.eql(u8, class_name, "bracket-match") or std.mem.eql(u8, class_name, "bracket-match-inline")) return CellFlag.bracket_match;
    if (std.mem.eql(u8, class_name, "hoverHighlight")) return CellFlag.hover_highlight;
    if (std.mem.eql(u8, class_name, "wordHighlightText")) return CellFlag.word_highlight_text;
    if (std.mem.eql(u8, class_name, "wordHighlight")) return CellFlag.word_highlight;
    if (std.mem.eql(u8, class_name, "wordHighlightStrong")) return CellFlag.word_highlight_strong;
    if (std.mem.eql(u8, class_name, "snippet-placeholder")) return CellFlag.snippet_placeholder;
    if (std.mem.eql(u8, class_name, "finish-snippet-placeholder")) return CellFlag.finish_snippet_placeholder;
    if (std.mem.eql(u8, class_name, "valueSetReplacement")) return CellFlag.value_set_replacement;
    if (std.mem.eql(u8, class_name, "rangeHighlight")) return CellFlag.search_range_highlight;
    if (std.mem.eql(u8, class_name, "symbolHighlight")) return CellFlag.symbol_highlight;
    if (std.mem.eql(u8, class_name, "quickfix-edit-highlight")) return CellFlag.quickfix_highlight;
    if (std.mem.eql(u8, class_name, "char-insert")) return CellFlag.char_insert;
    if (std.mem.eql(u8, class_name, "char-delete")) return CellFlag.char_delete;
    if (std.mem.eql(u8, class_name, "inline-deleted-text")) return CellFlag.inline_deleted_text;
    if (std.mem.eql(u8, class_name, "selection-flash")) return CellFlag.selection_flash;
    if (std.mem.eql(u8, class_name, "diff-deleted-selection")) return CellFlag.diff_deleted_selection;
    if (std.mem.eql(u8, class_name, "squiggly-error")) return CellFlag.diagnostic_error;
    if (std.mem.eql(u8, class_name, "squiggly-warning")) return CellFlag.diagnostic_warning;
    if (std.mem.eql(u8, class_name, "squiggly-info")) return CellFlag.diagnostic_info;
    if (std.mem.eql(u8, class_name, "squiggly-hint")) return CellFlag.diagnostic_hint;
    if (std.mem.eql(u8, class_name, "squiggly-unnecessary")) return CellFlag.diagnostic_unnecessary;
    if (std.mem.eql(u8, class_name, "squiggly-inline-unnecessary")) return CellFlag.diagnostic_inline_unnecessary;
    if (std.mem.eql(u8, class_name, "squiggly-inline-deprecated")) return CellFlag.diagnostic_deprecated;
    // `inline-selected-text` (the high-contrast selection rule) needs no bit:
    // the selected cell flag already carries the selection background and
    // foreground.
    return null;
}

fn ceilDiv(value: usize, divisor: usize) usize {
    return value / divisor + @intFromBool(value % divisor != 0);
}

fn color(rgb: [3]u8) ui.Color {
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
}

fn rgbOf(value: ui.Color) [3]u8 {
    return .{ value.r, value.g, value.b };
}

/// Terminal cells have no alpha, so upstream's `Color.transparent(0.3)`
/// guide color is composited over the editor background here.
fn fadeOver(value: ui.Color, alpha: f32, background: ui.Color) ui.Color {
    const a = std.math.clamp(alpha, 0, 1);
    const keep = 1 - a;
    return .{
        .r = mixChannel(value.r, background.r, a, keep),
        .g = mixChannel(value.g, background.g, a, keep),
        .b = mixChannel(value.b, background.b, a, keep),
    };
}

fn mixChannel(value: u8, background: u8, alpha: f32, keep: f32) u8 {
    const blended = @as(f32, @floatFromInt(value)) * alpha +
        @as(f32, @floatFromInt(background)) * keep;
    return @intFromFloat(@round(std.math.clamp(blended, 0, 255)));
}

fn rowText(view: *View, allocator: std.mem.Allocator, row: usize) ![]u8 {
    return view.surface.grid().rowText(allocator, row);
}

fn numberedLines(allocator: std.mem.Allocator, count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buffer: [32]u8 = undefined;
    for (0..count) |index| {
        if (index != 0) try out.append(allocator, '\n');
        const text = try std.fmt.bufPrint(&buffer, "line{d}", .{index});
        try out.appendSlice(allocator, text);
    }
    return out.toOwnedSlice(allocator);
}

test "View: text, gutter and status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 80, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.setStatusText("test status", "");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const row0 = try rowText(view, allocator, 0);
    defer allocator.free(row0);
    try std.testing.expect(std.mem.indexOf(u8, row0, "1") != null);
    try std.testing.expect(std.mem.indexOf(u8, row0, "a") != null);

    const row1 = try rowText(view, allocator, 1);
    defer allocator.free(row1);
    try std.testing.expect(std.mem.indexOf(u8, row1, "2") != null);
    try std.testing.expect(std.mem.indexOf(u8, row1, "b") != null);

    const status = try rowText(view, allocator, 4);
    defer allocator.free(status);
    try std.testing.expect(std.mem.indexOf(u8, status, "test status") != null);

    const cursor = view.cursorCell().?;
    try std.testing.expectEqual(@as(usize, 0), cursor.row);
    try std.testing.expectEqual(editor.gutterWidth(), cursor.col);
}

test "View: content requests text, chrome requests default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setStatusText("test status", "");

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    // Text cells, the empty space after the line, and the content area below
    // the last line all take the browser's I-beam.
    try std.testing.expectEqual(ui.Pointer.text, try view.pointerAt(editor.gutterWidth(), 0));
    try std.testing.expectEqual(ui.Pointer.text, try view.pointerAt(15, 0));
    try std.testing.expectEqual(ui.Pointer.text, try view.pointerAt(editor.gutterWidth(), 3));

    // Gutter, overview ruler/scrollbar and the status row keep the terminal
    // default; only the content root opts into text.
    try std.testing.expectEqual(ui.Pointer.default, try view.pointerAt(0, 0));
    try std.testing.expectEqual(ui.Pointer.default, try view.pointerAt(editor.screen_width - 1, 0));
    try std.testing.expectEqual(ui.Pointer.default, try view.pointerAt(3, editor.screen_height - 1));
}

test "View: CJK and tab runs keep the caret on the right cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "中\tq", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "中") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "q") != null);

    // The caret is at column 1, on the first cell after the gutter.
    const cursor = view.cursorCell().?;
    try std.testing.expectEqual(editor.gutterWidth(), cursor.col);

    try editor.setCursorPosition(Position.init(1, 5));
    try view.refresh();
    try std.testing.expectEqual(Cell{ .row = 0, .col = editor.gutterWidth() + 4 }, view.cursorCell().?);
}

test "View: wordWrap off scrolls long lines through the UI scroll view" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "0123456789abcdefghijklmnopqrstuvwxyz",
        "test.txt",
        20,
        3,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .Same, false);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 1), editor.viewLineCount());
    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '0'), grid.cluster[grid.index(gutter, 0)]);

    try std.testing.expect(editor.setScrollLeft(5));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const scrolled = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '5'), scrolled.cluster[scrolled.index(gutter, 0)]);
    // The gutter stays fixed while the text scrolls.
    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "1") != null);

    try std.testing.expect(editor.setScrollLeft(0));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const reset = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '0'), reset.cluster[reset.index(gutter, 0)]);

    // The editor scrollbar consumes the horizontal wheel; the UI scroll
    // viewport mirrors ViewLayout's position during rendering.
    var wheel = ui.MouseEvent{ .kind = .wheel, .x = gutter + 1, .y = 0, .delta_x = 4 };
    _ = try view.dispatchMouse(&wheel);
    try std.testing.expectEqual(@as(usize, 4), editor.scrollLeft());
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const wheeled = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '4'), wheeled.cluster[wheeled.index(gutter, 0)]);

    // Clicking a scrolled cell maps through the same offset.
    var down = ui.MouseEvent{ .kind = .down, .x = gutter, .y = 0, .button = .left };
    _ = try view.dispatchMouse(&down);
    try std.testing.expectEqual(@as(usize, 5), editor.modelCursorPosition().column);

    // Moving the caret to the end reveals the far side of the long line.
    try editor.setCursorPosition(Position.init(1, 36));
    try std.testing.expect(editor.scrollLeft() > 0);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const tail = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 'o'), tail.cluster[tail.index(gutter, 0)]);
    try std.testing.expectEqual(Cell{ .row = 0, .col = gutter + 35 - editor.scrollLeft() }, view.cursorCell().?);

    try editor.setCursorPosition(Position.init(1, 1));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const head = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '0'), head.cluster[head.index(gutter, 0)]);
}

test "View: wrapped continuation leaves a blank gutter cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "abcdefghij klmno",
        "test.txt",
        12,
        6,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    var row: usize = 0;
    while (row < editor.textHeight()) : (row += 1) {
        const text = try rowText(view, allocator, row);
        defer allocator.free(text);
        // Upstream renders an empty line-number string for wrapped
        // continuation rows; neither the invented arrow nor a filler appears.
        try std.testing.expect(std.mem.indexOf(u8, text, "↪") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "~") == null);
    }
}

test "View: primary caret follows clicks and movement across wrapped rows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Five text cells per view line: abcde / fghij / klmno.
    const editor = try editor_all.createFromText(allocator, io, "abcdefghijklmno", "test.txt", 13, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(@as(usize, 3), editor.viewLineCount());

    var click = testMouse(.down, gutter + 2, 1);
    try std.testing.expect(try view.dispatchMouse(&click));
    try std.testing.expectEqual(Position.init(1, 8), editor.modelCursorPosition());
    try std.testing.expectEqual(Position.init(2, 3), editor.viewCursorPosition());
    try std.testing.expectEqual(Cell{ .row = 1, .col = gutter + 2 }, view.cursorCell().?);

    try editor.moveRight(false);
    try std.testing.expectEqual(Position.init(1, 9), editor.modelCursorPosition());
    try std.testing.expectEqual(Cell{ .row = 1, .col = gutter + 3 }, view.cursorCell().?);

    try editor.setCursorPosition(Position.init(1, 13));
    try std.testing.expectEqual(Position.init(3, 3), editor.viewCursorPosition());
    try std.testing.expectEqual(Cell{ .row = 2, .col = gutter + 2 }, view.cursorCell().?);
}

test "View: secondary caret uses its wrapped view column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 13, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    try editor.setSelections(&.{ Selection.init(1, 2, 1, 2), Selection.init(1, 8, 1, 8) });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    try std.testing.expectEqual(Cell{ .row = 0, .col = gutter + 1 }, view.cursorCell().?);
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 149, .g = 149, .b = 149 }),
        grid.bg[grid.index(gutter + 2, 1)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 30, .g = 30, .b = 30 }),
        grid.fg[grid.index(gutter + 2, 1)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter + 2, 1)] & ui.cell.Attr.inverse);
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter, 1)] & ui.cell.Attr.inverse);
}

test "View: secondary caret at the end of a line keeps its cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "alpha beta\ngamma delta", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    // The second caret is one past the last glyph, like `Ctrl+D` on the final
    // word of a line. Upstream paints it in the cell after the text.
    try editor.setSelections(&.{ Selection.init(1, 2, 1, 2), Selection.init(1, 11, 1, 11) });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const caret = ui.cell.packColor(.{ .r = 149, .g = 149, .b = 149 });
    try std.testing.expectEqual(Cell{ .row = 0, .col = gutter + 1 }, view.cursorCell().?);
    try std.testing.expectEqual(caret, grid.bg[grid.index(gutter + 10, 0)]);
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 30, .g = 30, .b = 30 }),
        grid.fg[grid.index(gutter + 10, 0)],
    );
    // The cell before the line-end caret keeps the editor background.
    try std.testing.expect(grid.bg[grid.index(gutter + 9, 0)] != caret);
}

test "View: line-end cursors paint the end cell of every line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "alpha beta\ngamma delta\nthird line",
        "test.txt",
        40,
        6,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    // `Editor: Add Cursors to Line Ends` places every caret one past its line.
    try editor.setSelections(&.{
        Selection.init(1, 11, 1, 11),
        Selection.init(2, 12, 2, 12),
        Selection.init(3, 11, 3, 11),
    });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const caret = ui.cell.packColor(.{ .r = 149, .g = 149, .b = 149 });
    // The primary caret stays the hardware cursor; the other two are cells.
    try std.testing.expectEqual(Cell{ .row = 0, .col = gutter + 10 }, view.cursorCell().?);
    try std.testing.expectEqual(caret, grid.bg[grid.index(gutter + 11, 1)]);
    try std.testing.expectEqual(caret, grid.bg[grid.index(gutter + 10, 2)]);
}

test "View: wrapped caret follows painted indentation tabs and wide characters" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = "    abcdefghijklmnop 中\tQ";
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 20, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.on, 80, .Same, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    // Q follows a wide character and a tab on an indented continuation.
    try editor.setCursorPosition(Position.init(1, text.len));
    const position = editor.viewCursorPosition();
    try std.testing.expect(position.lineNumber > 1);
    const data = try editor.viewLineData(position.lineNumber);
    try std.testing.expect(data.minColumn > 1);
    try std.testing.expect(std.mem.indexOf(u8, data.content, "中\tQ") != null);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const cursor = view.cursorCell().?;
    try std.testing.expect(cursor.col > editor.gutterWidth() + data.minColumn - 1);
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 'Q'), grid.cluster[grid.index(cursor.col, cursor.row)]);
}

test "View: selection paints the theme background and dims covered text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.moveRight(true);
    try editor.moveRight(true);

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    // No theme is installed: the dark registry default is the selection
    // background and plain text is the terminal default, so the covered glyph
    // is composited from the fallback foreground.
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(color([3]u8{ 154, 167, 179 })),
        grid.fg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter, 0)] & ui.cell.Attr.inverse);

    // The unselected cell keeps the current-line background and no inverse
    // video: only the selection cells are covered.
    try std.testing.expectEqual(
        ui.cell.packColor(color(current_line_background)),
        grid.bg[grid.index(gutter + 2, 0)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter + 2, 0)] & ui.cell.Attr.inverse);
}

test "View: selection spans wrapped continuation rows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Six gutter columns and the two-column overview ruler leave five text
    // columns, so this wraps as abcde / fghij.
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 13, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelection(Range.init(1, 1, 1, 11));

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
    // Both visual rows belong to the selected model line; the continuation row
    // must carry the selection background from its first cell.
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[grid.index(gutter, 1)],
    );
}

test "View: selection uses the installed theme colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.moveRight(true);
    try editor.moveRight(true);

    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.selectionBackground", "#123456" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0x12, .g = 0x34, .b = 0x56 }),
        grid.bg[grid.index(gutter, 0)],
    );
    // `editor.foreground` (#e0e0e0) composited 30% toward the selection color.
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 162, .g = 172, .b = 183 }),
        grid.fg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter, 0)] & ui.cell.Attr.inverse);
}

test "View: highlight backgrounds composite over a selection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "foo foo", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelection(Range.init(1, 1, 1, 4));

    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-occurrences", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.selectionBackground", "#204080" },
        .{ "editor.inactiveSelectionBackground", "#204080" },
        // Half-transparent gray: the browser stacks it over the selection.
        .{ "editor.wordHighlightBackground", "#80808080" },
        .{ "editor.findMatchBackground", "#80808080" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());
    try view.setWordHighlights(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 4), .kind = .word_highlight },
        .{ .range = Range.init(1, 5, 1, 8), .kind = .word_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    // Selection #204080 under the half-transparent #808080 highlight.
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 80, .g = 96, .b = 128 }),
        grid.bg[grid.index(gutter, 0)],
    );
    // The unselected occurrence is the same highlight over the editor
    // background, so the two ranges stay visually distinct.
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 72, .g = 72, .b = 72 }),
        grid.bg[grid.index(gutter + 4, 0)],
    );
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != grid.bg[grid.index(gutter + 4, 0)]);

    // Helix's search selection is also the current find match. The match
    // highlight must composite with the selection too, not cover it.
    try view.setWordHighlights(&.{});
    try view.setSearchHighlights(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 4), .kind = .current_find_match },
    });
    try view.refresh();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 80, .g = 96, .b = 128 }),
        view.surface.grid().bg[view.surface.grid().index(gutter, 0)],
    );

    // An opaque highlight cannot blend, so the selection keeps the cell rather
    // than disappearing under the match color.
    const opaque_theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-opaque", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.selectionBackground", "#204080" },
        .{ "editor.inactiveSelectionBackground", "#204080" },
        .{ "editor.findMatchBackground", "#808080" },
    });
    defer opaque_theme.deinit();
    const opaque_palette = theme_colors_mod.ThemeColors.init(opaque_theme);
    view.setThemeColors(opaque_palette.interface());
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0x20, .g = 0x40, .b = 0x80 }),
        view.surface.grid().bg[view.surface.grid().index(gutter, 0)],
    );
}

test "View: inactive selection uses the inactive theme color" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.moveRight(true);
    try editor.moveRight(true);

    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-inactive", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.selectionBackground", "#123456" },
        .{ "editor.inactiveSelectionBackground", "#654321" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0x65, .g = 0x43, .b = 0x21 }),
        view.surface.grid().bg[view.surface.grid().index(gutter + 1, 0)],
    );

    _ = view.setFocused(true);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0x12, .g = 0x34, .b = 0x56 }),
        view.surface.grid().bg[view.surface.grid().index(gutter + 1, 0)],
    );
}

test "View: forwards sticky go-to-definition to the attached host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "fn main() {}\n", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const Probe = struct {
        calls: usize = 0,
        fn go(context: *anyopaque, _: Position) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
        }
    };
    var probe = Probe{};
    view.attachStickyDefinition(&probe, Probe.go, null);
    var host = view.stickyScrollHost();
    const iface = host.interface();
    iface.go_to_definition.?(&host, Position.init(1, 1));
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

test "View: focused standalone view exposes the hardware caret" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    try view.refresh();
    try view.paint();
    const presentation = view.cursorPresentation() orelse return error.MissingCaret;
    try std.testing.expectEqual(@as(usize, 0), presentation.cell.row);
}

test "View: current-line border paints on the cell-border plane" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark-border", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.lineHighlightBorder", "#ff0000" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    view.surface.setCellBorders(true);
    view.setThemeColors(palette.interface());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const cell = grid.index(editor.gutterWidth() + 1, 0);
    try std.testing.expect(grid.border[cell] != 0);
}

test "View: high contrast selection uses the selection foreground" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.moveRight(true);
    try editor.moveRight(true);

    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-hc-black", &.{
        .{ "editor.background", "#000000" },
        .{ "editor.foreground", "#ffffff" },
        .{ "editor.selectionBackground", "#ffffff" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    try std.testing.expectEqual(theme_mod.ColorScheme.HIGH_CONTRAST_DARK, palette.theme.theme_type);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 255, .g = 255, .b = 255 }),
        grid.bg[grid.index(gutter, 0)],
    );
    // High contrast keeps the opaque selection foreground, not a blend of
    // `editor.foreground`.
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 0, .g = 0, .b = 0 }),
        grid.fg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[grid.index(gutter, 0)] & ui.cell.Attr.inverse);
}

test "View: selection shows whitespace markers by default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a b\tc d", "test.txt", 30, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 5)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    // The upstream default (`editor.renderWhitespace: selection`) replaces the
    // covered space with a middot and the covered tab with a rightwards arrow;
    // the whitespace after the selection is untouched.
    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "a\u{00B7}b\u{2192}c d") != null);

    // Clearing the selection restores the plain text: the markers are driven by
    // the same selection state the selection background uses.
    try editor.setSelections(&[_]Selection{Selection.init(1, 5, 1, 5)});
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const cleared = try rowText(view, allocator, 0);
    defer allocator.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "a b c d") != null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\u{00B7}") == null);
}

test "View: editor.renderWhitespace setting overrides the selection default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a b c", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 4)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const Settings = struct {
        value: std.json.Value = .{ .string = "none" },

        fn get(context: *anyopaque, key: []const u8, _: ?[]const u8, _: ?[]const u8) ?*const std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (!std.mem.eql(u8, key, "editor.renderWhitespace")) return null;
            return &self.value;
        }
    };
    var settings = Settings{};
    _ = try view.applyEditorSettings(.{ .context = &settings, .get_value = Settings.get }, null, null);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "a b c") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\u{00B7}") == null);
}

test "View: refresh keeps the frame diff and the cursor visible" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var first: std.Io.Writer.Allocating = .init(allocator);
    defer first.deinit();
    try view.renderAnsi(&first.writer);
    try std.testing.expect(first.written().len > 0);

    var unchanged: std.Io.Writer.Allocating = .init(allocator);
    defer unchanged.deinit();
    try view.refresh();
    try view.renderAnsi(&unchanged.writer);
    try std.testing.expectEqual(@as(usize, 0), unchanged.written().len);

    try editor.moveDown(false);
    try view.refresh();
    var moved: std.Io.Writer.Allocating = .init(allocator);
    defer moved.deinit();
    try view.renderAnsi(&moved.writer);
    try std.testing.expect(moved.written().len > 0);
    try std.testing.expectEqual(@as(usize, 1), view.cursorCell().?.row);
}

const TestOverlay = struct {
    focused: bool = false,
    node: ?*ui.Node = null,
    keys: usize = 0,

    fn overlay(self: *TestOverlay) editorBrowser.IOverlayWidget {
        return .{
            .context = self,
            .get_id = getId,
            .get_position = getPosition,
            .width = width,
            .height = height,
            .build = build,
            .focus_node = focusNode,
            .is_focused = isFocused,
        };
    }

    fn getId(context: *anyopaque) []const u8 {
        _ = context;
        return "test.overlay";
    }

    fn getPosition(context: *anyopaque) editorBrowser.OverlayWidgetPositionPreference {
        _ = context;
        return .top_right_corner;
    }

    fn width(context: *anyopaque, cols: usize) usize {
        _ = context;
        return @min(cols, 6);
    }

    fn height(context: *anyopaque) usize {
        _ = context;
        return 1;
    }

    fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
        const self: *TestOverlay = @ptrCast(@alignCast(context));
        const node = try doc.createElement(.div);
        node.asElement().focusable = true;
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .reverse = true,
        });
        _ = try node.appendChild(try doc.createText("test"));
        try node.addEventListener(.{ .context = self, .key_down = onKey });
        self.node = node;
        return node;
    }

    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *TestOverlay = @ptrCast(@alignCast(context));
        return self.node;
    }

    fn isFocused(context: *anyopaque) bool {
        const self: *TestOverlay = @ptrCast(@alignCast(context));
        return self.focused;
    }

    fn onKey(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *TestOverlay = @ptrCast(@alignCast(context orelse return));
        self.keys += 1;
        event.stopPropagation();
        event.preventDefault();
    }
};

test "View: overlay widget is placed top-right and takes focused keys" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var overlay = TestOverlay{};
    try view.addOverlayWidget(overlay.overlay());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "test") != null);

    var event = ui.KeyEvent{ .key = .{ .char = 'x' } };
    try std.testing.expect(!view.dispatchKey(&event));

    overlay.focused = true;
    try view.refresh();
    try std.testing.expect(view.surface.document().activeElement() != null);
    try std.testing.expect(view.dispatchKey(&event));
    try std.testing.expectEqual(@as(usize, 1), overlay.keys);
}

const TestContentWidget = struct {
    position: Position,
    preference: editorBrowser.ContentWidgetPositionPreference = .below,
    preferences: []const editorBrowser.ContentWidgetPositionPreference = &.{},
    secondary: ?Position = null,
    width_cells: usize = 5,
    height_cells: usize = 1,
    node: ?*ui.Node = null,
    focused: bool = false,
    allow_overflow: bool = false,

    fn widget(self: *TestContentWidget) editorBrowser.IContentWidget {
        return .{
            .context = self,
            .get_id = getId,
            .get_position = getPosition,
            .width = width,
            .height = height,
            .build = build,
            .allow_editor_overflow = self.allow_overflow,
            .focus_node = focusNode,
            .is_focused = isFocused,
        };
    }

    fn getId(_: *anyopaque) []const u8 {
        return "test.content";
    }

    fn getPosition(context: *anyopaque) ?editorBrowser.IContentWidgetPosition {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        if (self.preferences.len > 0) {
            return .{ .position = self.position, .secondary_position = self.secondary, .preference = self.preferences };
        }
        return .{ .position = self.position, .secondary_position = self.secondary, .preference = switch (self.preference) {
            .above => &.{.above},
            .below => &.{.below},
            .exact => &.{.exact},
        } };
    }

    fn width(context: *anyopaque, cols: usize) usize {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        return @min(self.width_cells, cols);
    }

    fn height(context: *anyopaque) usize {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        return self.height_cells;
    }

    fn build(context: *anyopaque, doc: *ui.Document) !*ui.Node {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        const node = try doc.createElement(.div);
        node.asElement().focusable = true;
        try node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .reverse = true,
        });
        _ = try node.appendChild(try doc.createText("HOVER"));
        self.node = node;
        return node;
    }

    fn focusNode(context: *anyopaque) ?*ui.Node {
        const self: *TestContentWidget = @ptrCast(@alignCast(context));
        return self.node;
    }

    fn isFocused(context: *anyopaque) bool {
        return @as(*@This(), @ptrCast(@alignCast(context))).focused;
    }
};

test "View: content widget anchors to a model position" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdef", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var widget = TestContentWidget{
        .position = Position.init(1, 3),
        .width_cells = 7,
        .height_cells = 1,
    };
    try view.addContentWidget(widget.widget());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 1), view.terminal_view_host.viewRef().contentWidgets().entries.items.len);
    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    // Column 3 starts at the second cell of the text area.
    try std.testing.expectEqual(editor.gutterWidth() + 2, entry.left);
    try std.testing.expectEqual(@as(usize, 1), entry.top);

    const row = try rowText(view, allocator, 1);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "HOVER") != null);

    const target = try view.mouseTargetAt(entry.left + 1, entry.top);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_widget, target.type);
}

test "View: content widget anchors on a wrapped line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "aaaa bbbb cccc dddd", "test.txt", 23, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    // Text width is 17; the word wrap puts `dddd` on the second view line.
    try std.testing.expectEqual(@as(usize, 1), view.visibleRowOf(Position.init(1, 18)).?);
    try std.testing.expectEqual(@as(usize, 0), view.visibleRowOf(Position.init(1, 1)).?);

    var widget = TestContentWidget{
        .position = Position.init(1, 18),
        .width_cells = 5,
        .height_cells = 1,
    };
    try view.addContentWidget(widget.widget());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 2), view.terminal_view_host.viewRef().contentWidgets().entries.items[0].top);
    // Column 18 is the third cell of the wrapped segment.
    try std.testing.expectEqual(editor.gutterWidth() + 2, view.terminal_view_host.viewRef().contentWidgets().entries.items[0].left);
}

test "View: content widget flips above and clamps to the text area" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb\nc", "test.txt", 12, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var below = TestContentWidget{
        .position = Position.init(2, 1),
        .preference = .below,
        .width_cells = 5,
        .height_cells = 2,
    };
    try view.addContentWidget(below.widget());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    // Row 1 is the anchor; two rows below do not fit the three-row text area,
    // so the widget is clamped to its last two rows.
    try std.testing.expectEqual(@as(usize, 1), view.terminal_view_host.viewRef().contentWidgets().entries.items[0].top);

    below.preference = .above;
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 0), view.terminal_view_host.viewRef().contentWidgets().entries.items[0].top);
}

test "View: content widgets try preferences in order and retain their container" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb\nc", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    var widget = TestContentWidget{
        .position = Position.init(3, 1),
        .preferences = &.{ .below, .above },
        .width_cells = 5,
        .height_cells = 2,
        .focused = true,
    };
    try view.addContentWidget(widget.widget());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const entries = view.terminal_view_host.viewRef().contentWidgets().entries.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    // Below would need rows 3-4 of a three-row text area; the second
    // preference above fits and wins without the pass-2 clamp.
    try std.testing.expectEqual(@as(usize, 0), entries[0].top);
    try std.testing.expect(entries[0].reused == false);
    const container = entries[0].container;
    try std.testing.expectEqual(widget.node.?, view.surface.document().activeElement());

    // The container survives a repaint; only its subtree/focus is refreshed.
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const retained = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    try std.testing.expectEqual(container, retained.container);
    try std.testing.expect(retained.reused);
    try std.testing.expectEqual(widget.node.?, view.surface.document().activeElement());
}

test "View: content widget rebuilds after its document is reset" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abc", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    var widget = TestContentWidget{ .position = Position.init(1, 1), .focused = true };
    var registration = widget.widget();
    registration.update = struct {
        fn update(_: *anyopaque, _: *ui.Document, _: *ui.Node) !bool {
            return error.UpdatedDiscardedNode;
        }
    }.update;
    try view.addContentWidget(registration);
    try view.refresh();
    try std.testing.expectEqual(widget.node.?, view.surface.document().activeElement());

    try view.setStatusBarVisible(false);
    try view.refresh();
    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    try std.testing.expect(!entry.reused);
    try std.testing.expectEqual(view.content_widgets_root, entry.container.parent);
    try std.testing.expectEqual(entry.child, view.surface.document().activeElement());
}

test "View: exact content widgets stay at the caret and only clamp their extent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdef", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    var widget = TestContentWidget{
        .position = Position.init(1, 3),
        .preference = .exact,
        .width_cells = 40,
        .height_cells = 1,
    };
    try view.addContentWidget(widget.widget());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    try std.testing.expectEqual(editor.gutterWidth() + 2, entry.left);
    try std.testing.expect(entry.left + entry.width <= editor.textAreaRight());
    try std.testing.expect(entry.width > 1);
}

test "View: overflowing content widgets render in the overflow host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdef", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.terminal_view_host.options.set(.allowOverflow, true);

    var widget = TestContentWidget{
        .position = Position.init(1, 2),
        .preference = .exact,
        .width_cells = 30,
        .height_cells = 1,
        .allow_overflow = true,
    };
    try view.addContentWidget(widget.widget());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    try std.testing.expectEqual(view.overflowing_content_widgets_root.?, entry.container.parent.?);
    // The overflowing box keeps the anchor and may extend past textRight.
    try std.testing.expectEqual(editor.gutterWidth() + 1, entry.left);
    try std.testing.expect(entry.left + entry.width > editor.textAreaRight());
}

test "View: bracket colorization paints nesting levels" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{ [ ] }\nplain", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(2, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const level0 = dark_bracket_highlight_colors[0];
    const level1 = dark_bracket_highlight_colors[1];
    const open_brace = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(level0[0], open_brace.r);
    try std.testing.expectEqual(level0[1], open_brace.g);
    try std.testing.expectEqual(level0[2], open_brace.b);
    const open_bracket = ui.cell.unpackColor(grid.fg[grid.index(gutter + 2, 0)]);
    try std.testing.expectEqual(level1[0], open_bracket.r);
    try std.testing.expectEqual(level1[1], open_bracket.g);
    try std.testing.expectEqual(level1[2], open_bracket.b);
    const close_bracket = ui.cell.unpackColor(grid.fg[grid.index(gutter + 4, 0)]);
    try std.testing.expectEqual(level1[0], close_bracket.r);
    const close_brace = ui.cell.unpackColor(grid.fg[grid.index(gutter + 6, 0)]);
    try std.testing.expectEqual(level0[0], close_brace.r);
}

test "View: unexpected closing bracket paints red" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "}\nplain", "test.zig", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.setCursorPosition(Position.init(2, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const closed = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(dark_unexpected_bracket_color[0], closed.r);
    try std.testing.expectEqual(dark_unexpected_bracket_color[1], closed.g);
    try std.testing.expectEqual(dark_unexpected_bracket_color[2], closed.b);
}

test "View: bracket match keeps the colorized foreground" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{ x }", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(1, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    // The bracket-match decoration adds a background, but the upstream
    // `.bracket-match` rule never overrides the colorization foreground.
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != 0);
    const bracket = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(dark_bracket_highlight_colors[0][0], bracket.r);
    try std.testing.expectEqual(dark_bracket_highlight_colors[0][1], bracket.g);
    try std.testing.expectEqual(dark_bracket_highlight_colors[0][2], bracket.b);
}

test "View: bracket colorization respects theme colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "{ x }\nplain", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(2, 1));

    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorBracketHighlight.foreground1", "#010203" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const open_brace = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(@as(u8, 1), open_brace.r);
    try std.testing.expectEqual(@as(u8, 2), open_brace.g);
    try std.testing.expectEqual(@as(u8, 3), open_brace.b);
}

test "View: disabling bracket colorization leaves token colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "{ x }\nplain", "test.zig", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.setCursorPosition(Position.init(2, 1));
    editor.model.updateOptions(.{
        .tabSize = null,
        .indentSize = null,
        .insertSpaces = null,
        .trimAutoWhitespace = null,
        .bracketColorizationOptions = .{ .enabled = false, .independentColorPoolPerBracketType = false },
    });

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const open_brace = ui.cell.unpackColor(grid.fg[grid.index(gutter, 0)]);
    try std.testing.expect(!(open_brace.r == 255 and open_brace.g == 215 and open_brace.b == 0));
}

test "View: strings are not bracket-colorized after eager tokenization" {
    @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(std.testing.io, "zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "\"{\"\n{\n}\nplain", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(4, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const in_string = ui.cell.unpackColor(grid.fg[grid.index(gutter + 1, 0)]);
    try std.testing.expect(!(in_string.r == 255 and in_string.g == 215 and in_string.b == 0));
    const opening = ui.cell.unpackColor(grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(@as(u8, 255), opening.r);
    try std.testing.expectEqual(@as(u8, 215), opening.g);
    try std.testing.expectEqual(@as(u8, 0), opening.b);
}

test "View: word highlight decorations paint text and strong colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "word word", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setWordHighlights(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 5), .kind = .word_highlight_text },
        .{ .range = Range.init(1, 6, 1, 10), .kind = .word_highlight_strong },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const text = ui.cell.unpackColor(grid.bg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(@as(u8, 71), text.r);
    try std.testing.expectEqual(@as(u8, 71), text.g);
    const strong = ui.cell.unpackColor(grid.bg[grid.index(gutter + 5, 0)]);
    try std.testing.expectEqual(@as(u8, 8), strong.r);
    try std.testing.expectEqual(@as(u8, 61), strong.g);
    try std.testing.expectEqual(@as(u8, 91), strong.b);
}

test "View: hover highlight paints the anchor range" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdef", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setHoverDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 2, 1, 5), .kind = .hover_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    // Columns 2..4 of the text are highlighted.
    const background = grid.bg[grid.index(editor.gutterWidth() + 1, 0)];
    try std.testing.expect(background != 0);
}

test "View: guides from folded hidden lines do not overwrite text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "pub const Description = struct {\n    label: []u8,\n    description: []u8,\n\n    pub fn deinit(self: Description, allocator: Allocator) void {\n        allocator.free(self.label);\n    }\n};\n",
        "test.zig",
        50,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    try editor.setCursorPosition(Position.init(1, 1));
    try folding_contribution.get(editor).?.foldAtCursor();
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "│") == null);
    try std.testing.expect(std.mem.indexOf(u8, row, "pub const Description") != null);
}

test "View: gutter fold control collapses and expands a region" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        8,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    // Folding is computed by the debounced pass in the running workbench;
    // the test wants the markers on its first frame.
    editor.refreshFoldingIfDirty();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    // `mouseover` is the upstream default: an expanded control is hidden until
    // the pointer is over the gutter.
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(gutter - 1, 0)]);

    // The upstream rule is `.margin-view-overlays:hover`, so hovering the
    // line-number cell reveals the fold control too.
    var hover = testMouse(.move, 0, 0);
    _ = try view.dispatchMouse(&hover);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(u32, '▾'), grid.cluster[grid.index(gutter - 1, 0)]);
    const target = try view.mouseTargetAt(gutter - 1, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_line_decorations, target.type);

    var down = testMouse(.down, gutter - 1, 0);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
    try std.testing.expectEqual(@as(usize, 5), editor.modelLineNumber(2));

    // A collapsed control stays visible without hover.
    var leave = testMouse(.move, gutter + 2, 1);
    _ = try view.dispatchMouse(&leave);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(u32, '▸'), grid.cluster[grid.index(gutter - 1, 0)]);
    const row1 = try rowText(view, allocator, 1);
    defer allocator.free(row1);
    try std.testing.expect(std.mem.indexOf(u8, row1, "5") != null);
    // The reused rendered line must follow the new view-line mapping: row 2
    // is now model line 5, not the hidden `void f()` line.
    try std.testing.expect(std.mem.indexOf(u8, row1, "void f") == null);
    try std.testing.expect(std.mem.indexOf(u8, row1, "}") != null);
    // The collapsed line paints its folded-background tint.
    const folded_bg = grid.bg[grid.index(gutter, 0)];
    const unfolded_bg = grid.bg[grid.index(gutter, 1)];
    try std.testing.expect(folded_bg != unfolded_bg);

    var up = testMouse(.up, gutter - 1, 0);
    _ = try view.dispatchMouse(&up);
    var down_again = testMouse(.down, gutter - 1, 0);
    try std.testing.expect(try view.dispatchMouse(&down_again));
    try std.testing.expectEqual(@as(usize, 5), editor.viewLineCount());
    try view.renderAnsi(&out.writer);
    const unfolded_row1 = try rowText(view, allocator, 1);
    defer allocator.free(unfolded_row1);
    try std.testing.expect(std.mem.indexOf(u8, unfolded_row1, "void f") != null);
}

test "View: folding keeps a scrolled viewport at the same model line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "pub const A = struct {\n    x: u8,\n};\npub const B = struct {\n    y: u8,\n};\npub const C = struct {\n    z: u8,\n};\n",
        "test.zig",
        40,
        6,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    // Cursor stays on line 1 while the viewport is scrolled to line 4.
    _ = editor.setTopViewLine(4);
    try view.refresh();
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());

    var down = testMouse(.down, editor.gutterWidth() - 1, 0);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());
    try std.testing.expectEqual(@as(usize, 4), editor.modelLineNumber(editor.topViewLine()));
}

test "View: model-anchored view zones render retained content and recompute on hiding" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "first\nsecond\nthird\nfourth", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const Accessor = editorBrowser.IViewZoneChangeAccessor;
    const State = struct {
        id: []const u8 = "",
        computed_height: usize = 0,
        top: f64 = 0,
        builds: usize = 0,
        fn build(context: ?*anyopaque, doc: *ui.Document, _: editorBrowser.IViewZone.RenderInfo) anyerror!*ui.Node {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.builds += 1;
            const node = try doc.createElement(.div);
            const text = try doc.createText("zone text");
            _ = try node.appendChild(text);
            return node;
        }
        fn height(context: ?*anyopaque, value: usize) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.computed_height = value;
        }
        fn setTop(context: ?*anyopaque, value: f64) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.top = value;
        }
        fn add(self: *@This(), accessor: Accessor) anyerror!void {
            self.id = try accessor.addZone(.{
                .after_line_number = 1,
                .height_in_lines = 3,
                .context = self,
                .build = build,
                .on_computed_height = height,
                .on_dom_node_top = setTop,
                .suppress_mouse_down = true,
            });
        }
        fn remove(self: *@This(), accessor: Accessor) anyerror!void {
            try accessor.removeZone(self.id);
        }
    };
    var state = State{};
    const zones = view.viewZones();
    _ = try zones.changeViewZones(&state, State.add);
    try std.testing.expectEqual(@as(usize, 3), state.computed_height);
    try view.paint();
    try std.testing.expectEqual(@as(f64, 1), state.top);
    const text = try view.grid().rowText(allocator, 1);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "zone text") != null);
    try std.testing.expectEqual(@as(usize, 1), state.builds);
    const initial_node = view.zone_content_root.?.first_child;
    try std.testing.expect(initial_node != null);
    try std.testing.expect(editor.scrollViewLines(1));
    try view.paint();
    try std.testing.expectEqual(@as(f64, 0), state.top);
    try std.testing.expectEqual(initial_node, view.zone_content_root.?.first_child);
    try std.testing.expectEqual(@as(usize, 1), state.builds);
    const target = try view.mouseTargetAt(editor.gutterWidth(), 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_view_zone, target.type);
    try std.testing.expectEqualStrings(state.id, target.detail.?.view_zone.view_zone_id);

    try editor.setHiddenAreas(&.{Range.init(2, 1, 2, 2)});
    try std.testing.expectEqual(@as(usize, 0), state.computed_height);
    try view.paint();
    try std.testing.expect(view.zone_content_root.?.first_child == null);
    try editor.setHiddenAreas(&.{});
    try std.testing.expectEqual(@as(usize, 3), state.computed_height);
    try view.paint();
    try std.testing.expect(view.zone_content_root.?.first_child != null);
    _ = try zones.changeViewZones(&state, State.remove);
    try view.paint();
    try std.testing.expect(view.zone_content_root.?.first_child == null);
    try std.testing.expectEqual(@as(usize, 4), editor.model.getLineCount());
}

test "View: mouse target distinguishes text, empty area, gutter and status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc", "test.txt", 23, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const on_text = try view.mouseTargetAt(editor.gutterWidth() + 1, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_text, on_text.type);
    try std.testing.expectEqual(@as(usize, 2), on_text.position.?.column);

    const empty = try view.mouseTargetAt(15, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_empty, empty.type);
    const empty_detail = empty.detail.?.content_empty;
    try std.testing.expect(!empty_detail.is_after_lines);

    const after_lines = try view.mouseTargetAt(editor.gutterWidth(), 3);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_empty, after_lines.type);
    try std.testing.expect(after_lines.detail.?.content_empty.is_after_lines);
    try std.testing.expectEqual(Position.init(1, 4), after_lines.position.?);
    try std.testing.expectEqual(Position.init(1, 4), after_lines.view_position.?);
    var below = testMouse(.down, editor.gutterWidth(), 3);
    try std.testing.expect(try view.dispatchMouse(&below));
    try std.testing.expectEqual(Position.init(1, 4), editor.modelCursorPosition());

    const gutter = try view.mouseTargetAt(0, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_line_numbers, gutter.type);

    const status = try view.mouseTargetAt(3, 4);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.status, status.type);
}

test "View: the gutter keeps a blank cell before the text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    // Number column: right-aligned in `gutter - 1`; the last gutter cell is the
    // decorations/gap column; text starts at `gutter`.
    try std.testing.expectEqual(@as(u32, '1'), grid.cluster[grid.index(gutter - 2, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(gutter - 1, 0)]);
    try std.testing.expectEqual(@as(u32, 'a'), grid.cluster[grid.index(gutter, 0)]);
}

test "View: scrolling reuses the visible line DOM nodes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..50) |line| {
        var buffer: [32]u8 = undefined;
        const formatted = try std.fmt.bufPrint(&buffer, "line {d}\n", .{line + 1});
        try text.appendSlice(allocator, formatted);
    }
    const editor = try editor_all.createFromText(allocator, io, text.items, "test.txt", 30, 10);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const view_lines = view.terminal_view_host.viewRef().getViewLines();
    const first_window_start = view_lines.windowStart();
    const retained_number = first_window_start + 2;
    const retained = view_lines.lineAt(retained_number);
    const node_before = retained.dom_node orelse return error.TestUnexpectedResult;
    const text_before = node_before.first_child orelse return error.TestUnexpectedResult;
    const box_before = view.surface.box_tree.find(node_before) orelse return error.TestUnexpectedResult;
    const box_y_before = box_before.rect.floatY();
    // Equal token styles share one interned PaintStyle object (the CSS-class
    // analogue) rather than carrying a full Style per run.
    const neighbor = view_lines.lineAt(retained_number + 1).dom_node orelse return error.TestUnexpectedResult;
    const neighbor_run = neighbor.first_child orelse return error.TestUnexpectedResult;
    try std.testing.expect(text_before.paintStyle().? == neighbor_run.paintStyle().?);

    try std.testing.expect(editor.scrollViewLines(1));
    try view.refresh();
    try view.paint();

    try std.testing.expectEqual(first_window_start + 1, view_lines.windowStart());
    try std.testing.expectEqual(node_before, view_lines.lineAt(retained_number).dom_node.?);
    try std.testing.expectEqual(text_before, node_before.first_child.?);
    // The retained line's box is moved, not rebuilt or re-laid-out.
    try std.testing.expectEqual(box_before, view.surface.box_tree.find(node_before).?);
    try std.testing.expectEqual(box_y_before - 1, box_before.rect.floatY());

    const perf = view.perfCounters();
    try std.testing.expectEqual(@as(usize, 1), perf.full_box_solves);
    try std.testing.expectEqual(@as(usize, 1), perf.line_added);
    try std.testing.expectEqual(@as(usize, 0), perf.line_rebuilt);
    try std.testing.expectEqual(
        view_lines.windowEnd() - view_lines.windowStart(),
        perf.line_translated,
    );

    // The UI scroll view's content node holds exactly the windowed line nodes:
    // the leaving line was unlinked and the entering line got a node, so the
    // DOM count stays at the viewport size instead of growing with the document.
    const content_root = view.line_scroll.contentNode();
    var child_count: usize = 0;
    var child = content_root.first_child;
    while (child) |current| : (child = current.next) child_count += 1;
    try std.testing.expectEqual(view_lines.windowEnd() - view_lines.windowStart() + 1, child_count);
    try std.testing.expect(view_lines.lineAt(view_lines.windowEnd()).dom_node != null);
}

fn testMouse(kind: ui.MouseKind, x: usize, y: usize) ui.MouseEvent {
    return .{ .kind = kind, .x = x, .y = y, .button = .left };
}

test "View: a ruler after a multi-byte glyph checks the rendered cell, not the byte" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "é", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    // Column 2 is cell 1: the space after the two-byte `é`. The old byte check
    // inspected `content[1]` (a continuation byte) and suppressed the ruler.
    view.terminal_view_host.options.set(.rulers, &.{.{ .column = 2, .color = null }});
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const cell = grid.index(gutter + 1, 0);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[cell]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 90, .g = 90, .b = 90 }), grid.fg[cell]);
}

test "View: a left click places the caret and ignores gutter and status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc\ndef", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const gutter = editor.gutterWidth();
    var down = testMouse(.down, gutter + 1, 1);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().column);

    // The status row and the gutter are not text.
    try editor.setCursorPosition(Position.init(1, 2));
    var gutter_click = testMouse(.down, gutter -| 1, 0);
    try std.testing.expect(!try view.dispatchMouse(&gutter_click));
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().column);

    var status_click = testMouse(.down, gutter, 5);
    try std.testing.expect(!try view.dispatchMouse(&status_click));
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);

    // Past the end of the line clamps to its last column.
    var past_end = testMouse(.down, gutter + 20, 0);
    try std.testing.expect(try view.dispatchMouse(&past_end));
    try std.testing.expectEqual(@as(usize, 4), editor.modelCursorPosition().column);
}

test "View: clicks account for tabs, wide characters and wrapped lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "ab\tcd\na何b", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const gutter = editor.gutterWidth();

    // ab -> cells 0-1, tab -> 2-3, c -> 4, d -> 5.
    var tab_click = testMouse(.down, gutter + 4, 0);
    try std.testing.expect(try view.dispatchMouse(&tab_click));
    try std.testing.expectEqual(@as(usize, 4), editor.modelCursorPosition().column);

    // a -> cell 0, 何 -> cells 1-2, b -> cell 3.
    var wide_click = testMouse(.down, gutter + 3, 1);
    try std.testing.expect(try view.dispatchMouse(&wide_click));
    try std.testing.expectEqual(@as(usize, 5), editor.modelCursorPosition().column);
}

test "View: a click on a wrapped continuation maps to its model line" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 8, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try std.testing.expect(editor.viewLineCount() > 1);

    const expected = try editor.positionAtViewPoint(2, 0);
    var click = testMouse(.down, editor.gutterWidth(), 1);
    try std.testing.expect(try view.dispatchMouse(&click));
    try std.testing.expectEqual(expected.lineNumber, editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(expected.column, editor.modelCursorPosition().column);
}

test "View: click on a visible wrapped row does not reveal the next row" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "aaaa bbbbb ccccc ddddd eeeee fffff ggggg hhhhh iiiii jjjjj kkkkk lllll mmmmm nnnnn ooooo ppppp", "test.txt", 22, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.on, 80, .None, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    const row = editor.textHeight() - 1;
    const line = editor.viewLineAtViewportRow(row).?;
    try std.testing.expect(line < editor.viewLineCount());
    const scroll_top = editor.scrollTop();
    var click = testMouse(.down, editor.textAreaRight() - 1, row);
    try std.testing.expect(try view.dispatchMouse(&click));
    try std.testing.expectEqual(line, editor.viewCursorPosition().lineNumber);
    try std.testing.expectEqual(scroll_top, editor.scrollTop());
}

test "View: click on the visible horizontal edge does not scroll" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", "test.txt", 24, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .None, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    try std.testing.expect(editor.setScrollLeft(10));
    try view.refresh();
    var click = testMouse(.down, editor.gutterWidth(), 0);
    try std.testing.expect(try view.dispatchMouse(&click));
    try std.testing.expectEqual(@as(usize, 10), editor.scrollLeft());
}

test "View: click counts dispatch word line and document selections through ViewController" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "alpha beta\nsecond row\nthird row", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    const x = editor.gutterWidth() + 2;
    for (1..5) |count| {
        var down = testMouse(.down, x, 0);
        try std.testing.expect(try view.dispatchMouse(&down));
        var up = testMouse(.up, x, 0);
        _ = try view.dispatchMouse(&up);
        const selection = editor.modelSelection();
        switch (count) {
            1 => try std.testing.expect(selection.isEmpty()),
            2 => try std.testing.expectEqual(Selection.init(1, 1, 1, 6), selection),
            3 => try std.testing.expectEqual(Selection.init(1, 1, 2, 1), selection),
            4 => try std.testing.expectEqual(Selection.init(1, 1, 3, 10), selection),
            else => unreachable,
        }
    }
}

test "View: clicking line numbers and alt-clicking content use navigation commands" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "alpha beta\nsecond row\nthird row", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    var down = testMouse(.down, 2, 1);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(Selection.init(2, 1, 3, 1), editor.modelSelection());
    var up = testMouse(.up, 2, 1);
    _ = try view.dispatchMouse(&up);
    down = testMouse(.down, editor.gutterWidth() + 1, 0);
    _ = try view.dispatchMouse(&down);
    up = testMouse(.up, editor.gutterWidth() + 1, 0);
    _ = try view.dispatchMouse(&up);
    down = testMouse(.down, editor.gutterWidth() + 1, 2);
    down.mods.alt = true;
    _ = try view.dispatchMouse(&down);
    try std.testing.expectEqual(@as(usize, 2), editor.cursorCount());
}

test "View: deferred horizontal reveal waits for rendering and cancels on external scroll" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\n2\n3\n4\n5\nabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", "test.txt", 24, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .None, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    const event = @import("../vs/editor/common/viewEvents.zig").ViewEvent{ .ViewRevealRangeRequest = .{
        .source = "api",
        .minimalReveal = true,
        .range = Range.init(6, 50, 6, 50),
        .selections = null,
        .verticalType = .Simple,
        .revealHorizontal = true,
        .scrollType = .Smooth,
    } };
    editor.emitViewEvent(event);
    try std.testing.expectEqual(@as(usize, 0), editor.scrollLeft());
    try view.refresh();
    try std.testing.expect(editor.scrollLeft() > 0);
    var second = event;
    second.ViewRevealRangeRequest.range = Range.init(1, 1, 1, 1);
    editor.emitViewEvent(second);
    try std.testing.expect(editor.setScrollLeft(5));
    try view.refresh();
    try std.testing.expectEqual(@as(usize, 5), editor.scrollLeft());
}

test "View: shift-click extends and a drag selects without clicking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello world", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    const gutter = editor.gutterWidth();

    var first = testMouse(.down, gutter, 0);
    _ = try view.dispatchMouse(&first);
    var extend = testMouse(.down, gutter + 3, 0);
    extend.mods.shift = true;
    try std.testing.expect(try view.dispatchMouse(&extend));
    const extended = editor.modelSelection();
    try std.testing.expectEqual(@as(usize, 1), extended.selectionStartColumn);
    try std.testing.expectEqual(@as(usize, 4), extended.positionColumn);

    const ClickLog = struct {
        count: usize = 0,

        fn onClick(context: ?*anyopaque, _: *ui.MouseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context orelse return));
            self.count += 1;
        }
    };
    var clicks = ClickLog{};
    try view.surface.document().root.?.addEventListener(.{
        .context = &clicks,
        .click = ClickLog.onClick,
    });

    var down = testMouse(.down, gutter, 0);
    _ = try view.dispatchMouse(&down);
    var move = testMouse(.move, gutter + 4, 0);
    try std.testing.expect(try view.dispatchMouse(&move));
    const selected = editor.modelSelection();
    try std.testing.expectEqual(@as(usize, 1), selected.startColumn);
    try std.testing.expectEqual(@as(usize, 5), selected.endColumn);
    var up = testMouse(.up, gutter + 4, 0);
    try std.testing.expect(!try view.dispatchMouse(&up));
    try std.testing.expectEqual(@as(usize, 0), clicks.count);

    // A plain press and release still clicks.
    var plain_down = testMouse(.down, gutter, 0);
    _ = try view.dispatchMouse(&plain_down);
    var plain_up = testMouse(.up, gutter, 0);
    _ = try view.dispatchMouse(&plain_up);
    try std.testing.expectEqual(@as(usize, 1), clicks.count);
}

test "View: the wheel scrolls without moving the caret and clamps" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\nline11",
        "test.txt",
        40,
        5,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), editor.topViewLine());

    var down = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 0, .delta_y = 3 };
    try std.testing.expect(!try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());
    try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const row = try rowText(view, allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "line3") != null);
    // The caret is off-screen, so the hardware cursor has no cell.
    try std.testing.expectEqual(@as(?Cell, null), view.cursorCell());

    // The status row does not scroll.
    var status = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 4, .delta_y = 3 };
    try std.testing.expect(!try view.dispatchMouse(&status));
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());

    var up = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 0, .delta_y = -3 };
    _ = try view.dispatchMouse(&up);
    try std.testing.expectEqual(@as(usize, 1), editor.topViewLine());

    var end = ui.MouseEvent{ .kind = .wheel, .x = 1, .y = 0, .delta_y = 100 };
    _ = try view.dispatchMouse(&end);
    const max_top = editor.viewLineCount() - editor.textHeight() + 1;
    try std.testing.expectEqual(max_top, editor.topViewLine());

    // The next cursor move reveals the caret again.
    try editor.moveDown(false);
    try std.testing.expect(editor.topViewLine() <= editor.modelCursorPosition().lineNumber);
}

test "View: cursor presentation follows visibility and editor cursor style" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    _ = view.setFocused(true);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const root = view.root_node.?;
    try std.testing.expectEqual(root, view.surface.document().focusedElement().?);
    try std.testing.expectEqualStrings("textbox", root.getAttribute("role").?);
    try std.testing.expect(view.isFocused());

    const presentation = view.cursorPresentation().?;
    try std.testing.expectEqual(ui.screen.CursorShape.bar, presentation.shape);
    try std.testing.expect(presentation.blinking);

    _ = view.setFocused(false);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expect(view.cursorPresentation() == null);
}

test "View: matching brackets are highlighted while the cursor is on one" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "(a)\n(\n)\nx", "test.zig", 20, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    try editor.setCursorPosition(Position.init(1, 2));
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    var grid = view.surface.grid();
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter + 2, 0)]);

    // Cursor off any bracket clears the highlights.
    try editor.setCursorPosition(Position.init(4, 1));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    grid = view.surface.grid();
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != bracket_bg);
    try std.testing.expect(grid.bg[grid.index(gutter + 2, 0)] != bracket_bg);

    // A pair spanning lines highlights both brackets.
    try editor.setCursorPosition(Position.init(2, 2));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    grid = view.surface.grid();
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 2)]);
}

test "View: a focused widget hides bracket highlights" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "(a)", "test.zig", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 2));

    var overlay = TestOverlay{ .focused = true };
    try view.addOverlayWidget(overlay.overlay());
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const gutter = editor.gutterWidth();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    const grid = view.surface.grid();
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != bracket_bg);
}

test "View: typing an auto-closed bracket highlights the pair" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "", "test.zig", 20, 4, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");

    const view = try View.init(allocator, editor);
    defer view.deinit();

    try editor.typeCharacter("(");
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    const grid = view.surface.grid();
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 0)]);
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter + 1, 0)]);
}

test "View: bracket highlights stay on their wrapped segment" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "(abcdefghij)", "test.zig", 13, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.viewLineCount() > 1);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 2));
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    const grid = view.surface.grid();
    // The opening bracket is on the first segment.
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter, 0)]);
    // The last continuation is "j)"; its closing bracket is one cell in.
    try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(gutter + 1, 2)]);
    // Previous continuations must not get a mis-mapped cell at their start.
    try std.testing.expect(grid.bg[grid.index(gutter, 1)] != bracket_bg);
    try std.testing.expect(grid.bg[grid.index(gutter, 2)] != bracket_bg);
}

test "View: find decorations stay on their wrapped segment" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 14, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.viewLineCount() > 1);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 7, 1, 11), .kind = .find_match },
    });
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const match_bg = ui.cell.packColor(color(find_match_background));
    const grid = view.surface.grid();
    // "ghij" is the whole second segment: cells 0..3.
    var cell: usize = 0;
    while (cell < 4) : (cell += 1) {
        try std.testing.expectEqual(match_bg, grid.bg[grid.index(gutter + cell, 1)]);
    }
    try std.testing.expect(grid.bg[grid.index(gutter + 4, 1)] != match_bg);
    cell = 0;
    while (cell < 5) : (cell += 1) {
        try std.testing.expect(grid.bg[grid.index(gutter + cell, 0)] != match_bg);
    }
}

test "View: bracket highlights include the synthetic wrap indentation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "    (abcdefghij)", "test.zig", 14, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.viewLineCount() > 1);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 6));
    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const cols = view.surface.document().cols;
    const rows = editor.textHeight();
    const bracket_bg = ui.cell.packColor(color(bracket_match_background));
    const grid = view.surface.grid();

    var found_open = false;
    var found_close = false;
    var row: usize = 0;
    while (row < rows) : (row += 1) {
        var col = gutter;
        while (col < cols) : (col += 1) {
            const cluster = grid.cluster[grid.index(col, row)];
            if (cluster == '(') {
                found_open = true;
                try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(col, row)]);
            } else if (cluster == ')') {
                found_close = true;
                try std.testing.expectEqual(bracket_bg, grid.bg[grid.index(col, row)]);
            }
        }
    }
    try std.testing.expect(found_open);
    try std.testing.expect(found_close);

    // Synthetic indentation cells are not bracket cells.
    row = 1;
    while (row < rows) : (row += 1) {
        try std.testing.expect(grid.bg[grid.index(gutter, row)] != bracket_bg);
    }
}

test "View: right column paints markers and the overlapping thumb" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 20);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try editor.setCursorPosition(Position.init(8, 1));
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 2), .kind = .find_match },
        .{ .range = Range.init(10, 1, 10, 2), .kind = .find_match },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(usize, 2), view.scrollbar_width);
    const marker_col = cols - 2;
    const thumb_col = cols - 1;
    try std.testing.expectEqual(marker_col, editor.textAreaRight());

    const find_fg = ui.cell.packColor(color(overview_find_color));
    const thumb_fg = ui.cell.packColor(color(scrollbar_thumb_color));

    // Twenty lines in a seven-row track need a 2.45-cell thumb. The cursor
    // scrolls the viewport, so the exact thumb starts at the lower half of row
    // 0 and ends at the row 2 boundary; half-cell glyphs render both edges.
    try std.testing.expectEqual(@as(u32, '▗'), grid.cluster[grid.index(marker_col, 0)]);
    try std.testing.expectEqual(@as(u32, '▄'), grid.cluster[grid.index(thumb_col, 0)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(marker_col, 0)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(thumb_col, 0)]);
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(marker_col, 1)]);
    try std.testing.expectEqual(@as(u32, '█'), grid.cluster[grid.index(thumb_col, 1)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(marker_col, 1)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(thumb_col, 1)]);
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(marker_col, 2)]);
    try std.testing.expectEqual(@as(u32, '█'), grid.cluster[grid.index(thumb_col, 2)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(marker_col, 2)]);
    try std.testing.expectEqual(thumb_fg, grid.fg[grid.index(thumb_col, 2)]);
    // The second find spans the lower half of row 2 (covered by the thumb) and
    // the upper half of row 3, so its left lane is the upper-right quadrant of
    // the first cell.
    try std.testing.expectEqual(@as(u32, '▝'), grid.cluster[grid.index(marker_col, 3)]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(thumb_col, 3)]);
    try std.testing.expectEqual(find_fg, grid.fg[grid.index(marker_col, 3)]);

    // The shared area is two cells wide: the cell immediately to its left is
    // the end of the text area, not another scrollbar column. A background
    // fill (for example the scroll shadow) may materialize trailing cells as
    // spaces, so accept either an empty or a blank cell.
    try std.testing.expect(grid.cluster[grid.index(marker_col - 1, 0)] == 0 or
        grid.cluster[grid.index(marker_col - 1, 0)] == ' ');
    try std.testing.expect(grid.cluster[grid.index(marker_col - 1, 3)] == 0 or
        grid.cluster[grid.index(marker_col - 1, 3)] == ' ');
}

test "View: short document has no scrollbar thumb" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(2, 1, 2, 2), .kind = .find_match },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const marker_col = cols - 2;
    const thumb_col = cols - 1;
    const find_fg = ui.cell.packColor(color(overview_find_color));

    // Line 2 maps below the cursor row but no thumb is needed. Find uses the
    // first lane, so only the first cell's right half is filled.
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(marker_col, 1)]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(thumb_col, 1)]);
    try std.testing.expectEqual(find_fg, grid.fg[grid.index(marker_col, 1)]);
    const thumb_fg = ui.cell.packColor(color(scrollbar_thumb_color));
    var row: usize = 0;
    while (row < editor.textHeight()) : (row += 1) {
        try std.testing.expect(grid.fg[grid.index(marker_col, row)] != thumb_fg);
        try std.testing.expect(grid.fg[grid.index(thumb_col, row)] != thumb_fg);
    }
}

test "View: mouse target distinguishes overview ruler and scrollbar" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 20);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    const cols = editor.screen_width;

    const scrollbar = try view.mouseTargetAt(cols - 1, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.scrollbar, scrollbar.type);
    const ruler = try view.mouseTargetAt(cols - 2, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.scrollbar, ruler.type);

    const caret_before = editor.modelCursorPosition();
    var down = testMouse(.down, cols - 1, 4);
    try std.testing.expect(!try view.dispatchMouse(&down));
    var up = testMouse(.up, cols - 1, 4);
    try std.testing.expect(!try view.dispatchMouse(&up));
    try std.testing.expect(editor.topViewLine() > 1);
    try std.testing.expectEqual(caret_before.lineNumber, editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(caret_before.column, editor.modelCursorPosition().column);

    // Dragging the thumb maps row deltas through ScrollbarState.
    try std.testing.expect(editor.setTopViewLine(1));
    try view.refresh();
    var press = testMouse(.down, cols - 1, 0);
    try std.testing.expect(!try view.dispatchMouse(&press));
    var drag = testMouse(.move, cols - 1, 4);
    try std.testing.expect(!try view.dispatchMouse(&drag));
    var release = testMouse(.up, cols - 1, 4);
    try std.testing.expect(!try view.dispatchMouse(&release));
    try std.testing.expect(editor.topViewLine() > 1);
    try std.testing.expectEqual(caret_before.lineNumber, editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(caret_before.column, editor.modelCursorPosition().column);
}

test "View: narrow terminal hides the scrollbar columns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc", "test.txt", 4, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try std.testing.expectEqual(@as(usize, 0), view.scrollbar_width);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const target = try view.mouseTargetAt(cols - 1, 0);
    try std.testing.expect(target.type != .scrollbar);

    const grid = view.surface.grid();
    var row: usize = 0;
    while (row < editor.textHeight()) : (row += 1) {
        var col: usize = 0;
        while (col < cols) : (col += 1) {
            try std.testing.expect(grid.cluster[grid.index(col, row)] != '█');
        }
    }
}

test "View: overview markers honor the per-decoration flag" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb\nc", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var markers = std.array_list.Managed(decorationsOverviewRuler.Decoration).init(allocator);
    defer markers.deinit();
    try view.replaceModelDecorations(DecorationOwner.bracket, &[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 2), .kind = .bracket_match, .show_in_overview_ruler = false },
        .{ .range = Range.init(2, 1, 2, 2), .kind = .find_scope },
        .{ .range = Range.init(3, 1, 3, 2), .kind = .bracket_match },
    });
    try view.appendOverviewMarkers(&markers);
    try std.testing.expectEqual(@as(usize, 1), markers.items.len);
    try std.testing.expectEqual(@as(usize, 3), markers.items[0].start_line_number);
    try std.testing.expectEqual(overview_bracket_color, markers.items[0].color);
}

test "View: overview marker theme ids resolve at paint time" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-overview", &.{
        .{ "editorOverviewRuler.errorForeground", "#112233" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());

    var options = @import("../vs/editor/common/model.zig").ModelDecorationOptions.init("overview-test", .NeverGrowsWhenTypingAtEdges);
    options.overviewRuler = .{ .position = .Right, .color = .{ 255, 0, 0 }, .theme_id = "editorOverviewRuler.errorForeground" };
    const ids = try editor.model.deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 2), .options = &options }}, 0);
    defer allocator.free(ids);
    view.invalidate();
    var markers = std.array_list.Managed(decorationsOverviewRuler.Decoration).init(allocator);
    defer markers.deinit();
    try view.appendOverviewMarkers(&markers);
    try std.testing.expect(markers.items.len > 0);
    try std.testing.expectEqual([3]u8{ 0x11, 0x22, 0x33 }, markers.items[0].color);
}

test "View: overview markers follow wrapped view lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcdefghij", "test.txt", 13, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try std.testing.expect(editor.viewLineCount() > 1);

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var markers = std.array_list.Managed(decorationsOverviewRuler.Decoration).init(allocator);
    defer markers.deinit();
    try view.replaceModelDecorations(DecorationOwner.find, &[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 2), .kind = .find_match },
        .{ .range = Range.init(1, 7, 1, 9), .kind = .find_match },
    });
    try view.appendOverviewMarkers(&markers);
    // Adjacent wrapped lines of the same lane and color form one range.
    try std.testing.expectEqual(@as(usize, 1), markers.items.len);
    try std.testing.expectEqual(@as(usize, 1), markers.items[0].start_line_number);
    try std.testing.expectEqual(@as(usize, 2), markers.items[0].end_line_number);
}

test "View: three overview lanes use half-cell glyphs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb\nc\nd", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try editor.setCursorPosition(Position.init(1, 1));
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(2, 1, 2, 2), .kind = .find_match },
        .{ .range = Range.init(3, 1, 3, 2), .kind = .bracket_match },
        .{ .range = Range.init(4, 1, 4, 2), .kind = .word_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const first = cols - 2;
    const second = cols - 1;

    // Cursor: half-height upper edge across the full 1.5-cell width.
    try std.testing.expectEqual(@as(u32, '▝'), grid.cluster[grid.index(first, 0)]);
    try std.testing.expectEqual(@as(u32, '▀'), grid.cluster[grid.index(second, 0)]);
    // Find: left lane, right half of the first cell.
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(first, 1)]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(second, 1)]);
    // Bracket: right lane, right half of the second cell.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(first, 2)]);
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(second, 2)]);
    // Word: center lane, left half of the second cell.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(first, 3)]);
    try std.testing.expectEqual(@as(u32, '▌'), grid.cluster[grid.index(second, 3)]);
}

test "View: half-cell thumb uses quadrant edges" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 13);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try std.testing.expect(editor.setTopViewLine(2));
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const first = cols - 2;
    const second = cols - 1;

    // The exact thumb is 25/13 cells tall and starts at half a cell; both
    // edges quantize to half cells, so the lower half of row 0, all of row 1
    // and the upper half of row 2 are painted.
    try std.testing.expectEqual(@as(u32, '▗'), grid.cluster[grid.index(first, 0)]);
    try std.testing.expectEqual(@as(u32, '▄'), grid.cluster[grid.index(second, 0)]);
    try std.testing.expectEqual(@as(u32, '▐'), grid.cluster[grid.index(first, 1)]);
    try std.testing.expectEqual(@as(u32, '█'), grid.cluster[grid.index(second, 1)]);
    try std.testing.expectEqual(@as(u32, '▝'), grid.cluster[grid.index(first, 2)]);
    try std.testing.expectEqual(@as(u32, '▀'), grid.cluster[grid.index(second, 2)]);
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(first, 3)]);
}

test "View: half-cell markers use quadrant glyphs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 13);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(8, 1, 10, 2), .kind = .word_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const first = cols - 2;
    const second = cols - 1;
    const word_fg = ui.cell.packColor(color(overview_word_color));

    // Lines 8-10 project to half-cells 5..7: the lower half of row 2 and the
    // upper half of row 3. The center lane uses the left quadrants of the
    // second cell.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(first, 2)]);
    try std.testing.expectEqual(@as(u32, '▖'), grid.cluster[grid.index(second, 2)]);
    try std.testing.expectEqual(word_fg, grid.fg[grid.index(second, 2)]);
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(first, 3)]);
    try std.testing.expectEqual(@as(u32, '▘'), grid.cluster[grid.index(second, 3)]);
    try std.testing.expectEqual(word_fg, grid.fg[grid.index(second, 3)]);
}

test "View: single-line center marker uses one half-cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text = try numberedLines(allocator, 13);
    defer allocator.free(text);
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.viewLayout().configure(false, 0, 0, 0);
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(11, 1, 11, 2), .kind = .word_highlight },
    });
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const cols = view.surface.document().cols;
    const grid = view.surface.grid();
    const word_fg = ui.cell.packColor(color(overview_word_color));

    // Line 11 projects to half-cell 7, so the center lane is one half-cell
    // tall instead of expanding to a full row.
    try std.testing.expectEqual(@as(u32, ' '), grid.cluster[grid.index(cols - 2, 3)]);
    try std.testing.expectEqual(@as(u32, '▖'), grid.cluster[grid.index(cols - 1, 3)]);
    try std.testing.expectEqual(word_fg, grid.fg[grid.index(cols - 1, 3)]);
}

test "View: indent guides mark leading whitespace and blank lines" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "if x:\n" ++
        "    if y:\n" ++
        "        z()\n" ++
        "\n" ++
        "        w()\n" ++
        "    end\n" ++
        "end";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 9);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const guide_fg = ui.cell.packColor(color(indent_guide_color));
    const active_fg = ui.cell.packColor(color(indent_guide_active_color));

    // Level 1 on the first indented line. The caret is on the unindented first
    // line, which upstream treats as the start of the indented scope, so this
    // guide is the active scope.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 1)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 1)]);

    // Level 2 adds a normal guide at the next indentation column; the active
    // level-1 scope continues through the whole indented block.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter + 4, 2)]);

    // The blank line inherits both guides from the surrounding block.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 3)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 3)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter + 4, 3)]);

    // The unindented first and last lines have no guides.
    try std.testing.expectEqual(@as(u32, 'i'), grid.cluster[grid.index(gutter, 0)]);
    try std.testing.expectEqual(@as(u32, 'e'), grid.cluster[grid.index(gutter, 6)]);
}

test "View: rendered whitespace uses one theme color and guides paint over it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "fn  a  b\n" ++
        "    child\n" ++
        "        grand\n";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorWhitespace.foreground", "#00ff00" },
        .{ "editorIndentGuide.background1", "#ff0000" },
        .{ "editorIndentGuide.activeBackground1", "#ff0000" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    view.setThemeColors(palette.interface());

    view.terminal_view_host.options.set(.renderWhitespace, .all);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderWhitespace)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const whitespace_fg = ui.cell.packColor(.{ .r = 0, .g = 255, .b = 0 });
    const guide_fg = ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 });

    // Every rendered space is the same mid-dot, regardless of the token that
    // precedes or follows it.
    for ([_]usize{ 2, 3, 5, 6 }) |column| {
        try std.testing.expectEqual(@as(u32, 0x00B7), grid.cluster[grid.index(gutter + column, 0)]);
        try std.testing.expectEqual(whitespace_fg, grid.fg[grid.index(gutter + column, 0)]);
    }

    // The indentation guide wins the cell over the whitespace dot at both
    // nesting levels, and it keeps its own color.
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter, 1)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter + 4, 2)]);

    // The cells between the guides are still rendered whitespace.
    for ([_]usize{ 1, 2, 3, 5, 6, 7 }) |column| {
        try std.testing.expectEqual(@as(u32, 0x00B7), grid.cluster[grid.index(gutter + column, 2)]);
        try std.testing.expectEqual(whitespace_fg, grid.fg[grid.index(gutter + column, 2)]);
    }
}

test "View: space dot and tab arrow share the whitespace color" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "\tfoo bar\n", "test.txt", 30, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorWhitespace.foreground", "#00ff00" },
        .{ "editorIndentGuide.background1", "#ff0000" },
        .{ "editorIndentGuide.activeBackground1", "#ff0000" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    view.setThemeColors(palette.interface());

    view.terminal_view_host.options.set(.renderWhitespace, .all);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderWhitespace)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    // The tab expands to four cells. The indent guide keeps its first cell,
    // and the repeated `→` marker lands in the tab's padding at the next
    // column. The space after `foo` is the plain `·` marker.
    const arrow_cell = grid.index(gutter + 1, 0);
    const dot_cell = grid.index(gutter + 7, 0);
    try std.testing.expectEqual(@as(u32, 0x2192), grid.cluster[arrow_cell]);
    try std.testing.expectEqual(@as(u32, 0x00B7), grid.cluster[dot_cell]);
    // Both visible-whitespace glyphs paint the same `mtkw` color: the tab
    // marker must not pick up the guide color or a token color.
    const whitespace_fg = ui.cell.packColor(.{ .r = 0, .g = 255, .b = 0 });
    try std.testing.expectEqual(whitespace_fg, grid.fg[arrow_cell]);
    try std.testing.expectEqual(whitespace_fg, grid.fg[dot_cell]);
}

test "View: rendered whitespace falls back to a dimmed foreground" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a b", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.terminal_view_host.options.set(.renderWhitespace, .all);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderWhitespace)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const cell = grid.index(gutter + 1, 0);
    try std.testing.expectEqual(@as(u32, 0x00B7), grid.cluster[cell]);

    // Themes without `editorWhitespace.foreground` get the default foreground
    // faded over the editor background so the dot is dim but readable.
    const expected = fadeOver(
        color(default_text_color),
        whitespace_fallback_alpha,
        color([3]u8{ 30, 30, 33 }),
    );
    try std.testing.expectEqual(ui.cell.packColor(expected), grid.fg[cell]);
    try std.testing.expect(ui.cell.unpackColor(grid.fg[cell]).r < default_text_color[0]);
}

test "View: selected whitespace guide keeps the selection background" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "    x", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 5)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const guide = grid.index(gutter, 0);
    // The selected leading spaces render whitespace markers, but the guide
    // wins the shared cell. It must keep the selection background (the guide
    // text run has no background of its own) instead of dropping out of the
    // band as a dark cell, which is what the old inverse paint did.
    try std.testing.expectEqual(@as(u32, '\u{2502}'), grid.cluster[guide]);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[guide],
    );
    try std.testing.expectEqual(@as(u16, 0), grid.attrs[guide] & ui.cell.Attr.inverse);
    // The guide keeps its own foreground color rather than the terminal default.
    try std.testing.expect(grid.fg[guide] != 0);
}

test "View: selected tab renders its marker after the indent guide" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "\tfoo", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 5)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const guide_cell = grid.index(gutter, 0);
    const arrow_cell = grid.index(gutter + 1, 0);
    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    // The tab expands to four cells. The indent guide keeps its first cell and
    // the arrow is repeated in the next cell (one of the tab's padding cells),
    // so both stay visible while the selection is active.
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\u{2502}\u{2192}  foo") != null);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[guide_cell]);
    try std.testing.expectEqual(@as(u32, 0x2192), grid.cluster[arrow_cell]);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[guide_cell],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[arrow_cell],
    );

    // Without a selection there is no marker: the guide stays and the padding
    // cells are blank.
    try editor.setSelections(&[_]Selection{Selection.init(1, 5, 1, 5)});
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const cleared = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x2502), cleared.cluster[guide_cell]);
    try std.testing.expectEqual(@as(u32, ' '), cleared.cluster[arrow_cell]);
}

test "View: each selected tab renders after its own indent guide" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "\t\tfoo", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 3)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    // Two four-cell tabs and two indent guides: `│→  │→  foo`.
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\u{2502}\u{2192}  \u{2502}\u{2192}  foo") != null);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter, 0)]);
    try std.testing.expectEqual(@as(u32, 0x2192), grid.cluster[grid.index(gutter + 1, 0)]);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(gutter + 4, 0)]);
    try std.testing.expectEqual(@as(u32, 0x2192), grid.cluster[grid.index(gutter + 5, 0)]);
}

test "View: one-cell tab keeps its indent guide" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "\tfoo", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    // A one-cell tab has no padding cell to move the arrow into, so the guide
    // wins the shared cell and the marker is not visible.
    const Settings = struct {
        detect_indentation: std.json.Value = .{ .bool = false },
        tab_size: std.json.Value = .{ .integer = 1 },
        indent_size: std.json.Value = .{ .integer = 1 },

        fn get(context: *anyopaque, key: []const u8, _: ?[]const u8, _: ?[]const u8) ?*const std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, key, "editor.detectIndentation")) return &self.detect_indentation;
            if (std.mem.eql(u8, key, "editor.tabSize")) return &self.tab_size;
            if (std.mem.eql(u8, key, "editor.indentSize")) return &self.indent_size;
            return null;
        }
    };
    var settings = Settings{};
    _ = try editor.applyEditorSettings(.{ .context = &settings, .get_value = Settings.get }, null, null);

    try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 5)});

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const first_cell = grid.index(gutter, 0);
    const rendered = try rowText(view, allocator, 0);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\u{2502}foo") != null);
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[first_cell]);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        grid.bg[first_cell],
    );
}

test "View: indent guides honor per-level theme colors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "root\n" ++
        "    child\n" ++
        "        grand\n";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorIndentGuide.background1", "#ff0000" },
        .{ "editorIndentGuide.activeBackground1", "#aa0000" },
        .{ "editorIndentGuide.background2", "#00ff00" },
        .{ "editorIndentGuide.activeBackground2", "#00aa00" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    // The caret on `grand` makes line 3's level-2 guide the active scope;
    // line 2 keeps the normal level-1 color.
    try editor.setCursorPosition(Position.init(3, 1));
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setThemeColors(palette.interface());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const level1 = grid.fg[grid.index(gutter, 1)];
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 }), level1);
    const level2 = grid.fg[grid.index(gutter + 4, 2)];
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 0, .g = 170, .b = 0 }), level2);
}

test "View: bracket guides follow pairs and highlight the active pair" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "fn main() {\n" ++
        "    if (x) {\n" ++
        "        y();\n" ++
        "    }\n" ++
        "}";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    // Upstream defaults bracket-pair guides off; this test exercises them.
    view.terminal_view_host.options.set(.guides, .{ .bracket_pairs = .on, .highlight_active_bracket_pair = true, .indentation = true, .highlight_active_indentation = .on });
    try editor.setCursorPosition(Position.init(2, 1));
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    // Upstream derives guide colors from the bracket highlight color: the
    // active pair uses the full color, inactive guides use it at 30% opacity
    // composited over the editor background.
    const active_fg = ui.cell.packColor(color(dark_bracket_highlight_colors[0]));
    const inner_fg = ui.cell.packColor(fadeOver(
        color(dark_bracket_highlight_colors[1]),
        0.3,
        color([3]u8{ 30, 30, 33 }),
    ));

    // The opening line keeps its text; a guide is not painted over `f`.
    try std.testing.expectEqual(@as(u32, 'f'), grid.cluster[grid.index(gutter, 0)]);

    // Cursor line 2 is inside the outer pair, which is highlighted at column 0.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 1)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 3)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 3)]);

    // The inner pair has its own guide at column 4 and is not active.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(inner_fg, grid.fg[grid.index(gutter + 4, 2)]);
}

test "View: last visible line keeps bracket guides closing below the viewport" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "fn main() {\n" ++
        "    if (x) {\n" ++
        "        y();\n" ++
        "        z();\n" ++
        "    }\n" ++
        "}";
    // The status row leaves four text rows: lines 1-4 are visible.
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    // Distinct colors make the source of a guide unambiguous. The two pairs
    // use bracket levels 1 and 2, so both theme entries are needed.
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test-dark", &.{
        .{ "editor.background", "#101010" },
        .{ "editorIndentGuide.background1", "#00ff00" },
        .{ "editorIndentGuide.activeBackground1", "#00ff00" },
        .{ "editorIndentGuide.background2", "#00ff00" },
        .{ "editorIndentGuide.activeBackground2", "#00ff00" },
        .{ "editorBracketPairGuide.background1", "#ff0000" },
        .{ "editorBracketPairGuide.activeBackground1", "#ff0000" },
        .{ "editorBracketPairGuide.background2", "#ff0000" },
        .{ "editorBracketPairGuide.activeBackground2", "#ff0000" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    try editor.setCursorPosition(Position.init(3, 1));
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.terminal_view_host.options.set(.guides, .{ .bracket_pairs = .on, .highlight_active_bracket_pair = true, .indentation = true, .highlight_active_indentation = .on });
    view.setThemeColors(palette.interface());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const bracket_fg = ui.cell.packColor(.{ .r = 255, .g = 0, .b = 0 });

    // Line 3 sees the inner pair's guide at the shared level-2 cell.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(bracket_fg, grid.fg[grid.index(gutter + 4, 2)]);

    // The enclosing pairs close on lines 5 and 6, below the viewport. Upstream
    // `indentGuides.ts` requests `visibleEndLineNumber + 1` so those guides
    // still reach the last visible line; without it the active indent guide
    // takes over that cell with the wrong color and position.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 3)]);
    try std.testing.expectEqual(bracket_fg, grid.fg[grid.index(gutter, 3)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 3)]);
    try std.testing.expectEqual(bracket_fg, grid.fg[grid.index(gutter + 4, 3)]);
}

test "View: resizing the viewport recomputes guides for the new rows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "if x:\n" ++
        "    if y:\n" ++
        "        z()\n" ++
        "    w()\n" ++
        "end";
    // Height 3 reserves the status row, so only lines 1-2 are visible.
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.paint();

    // Grow the viewport; `z()` is now the last visible line and must receive
    // its new guides even though the size change raises no guide event.
    editor.setViewport(40, 6);
    view.invalidate();
    try view.paint();

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const guide_fg = ui.cell.packColor(color(indent_guide_color));
    const active_fg = ui.cell.packColor(color(indent_guide_active_color));
    // The caret on the unindented first line makes the level-1 scope active.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(guide_fg, grid.fg[grid.index(gutter + 4, 2)]);
}

test "View: active indentation guide follows the cursor scope" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "root\n" ++
        "    child\n" ++
        "        grand\n" ++
        "    sibling\n" ++
        "root";
    const editor = try editor_all.createFromText(allocator, io, text, "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(2, 1));
    try view.refresh();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    const active_fg = ui.cell.packColor(color(indent_guide_active_color));
    const normal_fg = ui.cell.packColor(color(indent_guide_color));

    // Upstream highlights the child scope opened by the caret line: `child`
    // opens `grand`, so line 3's level-2 guide is the active one.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 1)]);
    try std.testing.expectEqual(normal_fg, grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 2)]);
    try std.testing.expectEqual(normal_fg, grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter + 4, 2)]);
    try std.testing.expectEqual(active_fg, grid.fg[grid.index(gutter + 4, 2)]);

    // `sibling` and the closing `root` keep normal guides.
    try std.testing.expectEqual(@as(u32, '│'), grid.cluster[grid.index(gutter, 3)]);
    try std.testing.expectEqual(normal_fg, grid.fg[grid.index(gutter, 3)]);
}

test "View: contribution highlights are stored as model decorations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "alpha beta alpha", "test.txt", 40, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setDecorations(&[_]editorBrowser.Decoration{
        .{ .range = Range.init(1, 1, 1, 6), .kind = .find_match },
        .{ .range = Range.init(1, 12, 1, 17), .kind = .find_match },
    });

    const decorations = try editor.model.getAllDecorations(1, false);
    defer allocator.free(decorations);
    try std.testing.expectEqual(@as(usize, 2), decorations.len);
    try std.testing.expectEqualStrings("findMatch", decorations[0].options.className.?);

    try view.setDecorations(&.{});
    const cleared = try editor.model.getAllDecorations(1, false);
    defer allocator.free(cleared);
    try std.testing.expectEqual(@as(usize, 0), cleared.len);
}

test "view: snippet placeholder decoration classes map to cell flags" {
    try std.testing.expectEqual(CellFlag.snippet_placeholder, decorationBit("snippet-placeholder").?);
    try std.testing.expectEqual(CellFlag.finish_snippet_placeholder, decorationBit("finish-snippet-placeholder").?);
    try std.testing.expectEqual(CellFlag.value_set_replacement, decorationBit("valueSetReplacement").?);
}

test "view: diagnostic decoration classes map to cell flags" {
    try std.testing.expectEqual(CellFlag.diagnostic_error, decorationBit("squiggly-error").?);
    try std.testing.expectEqual(CellFlag.diagnostic_warning, decorationBit("squiggly-warning").?);
    try std.testing.expectEqual(CellFlag.diagnostic_info, decorationBit("squiggly-info").?);
    try std.testing.expectEqual(CellFlag.diagnostic_hint, decorationBit("squiggly-hint").?);
    try std.testing.expectEqual(CellFlag.diagnostic_unnecessary, decorationBit("squiggly-unnecessary").?);
    try std.testing.expectEqual(CellFlag.diagnostic_inline_unnecessary, decorationBit("squiggly-inline-unnecessary").?);
    try std.testing.expectEqual(CellFlag.diagnostic_deprecated, decorationBit("squiggly-inline-deprecated").?);
    try std.testing.expectEqual(CellFlag.search_range_highlight, decorationBit("rangeHighlight").?);
    try std.testing.expectEqual(CellFlag.symbol_highlight, decorationBit("symbolHighlight").?);
}

test "view: diagnostic flags select terminal underline styles" {
    var error_style = ui.style.PaintStyle{};
    applyFlagPaint(&error_style, CellFlag.diagnostic_error, null, false);
    try std.testing.expect(error_style.underline == true);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, error_style.underline_style);
    try std.testing.expectEqual(@as(u8, 241), error_style.color.?.r);
    try std.testing.expectEqual(@as(u8, 76), error_style.color.?.g);
    try std.testing.expectEqual(@as(u8, 76), error_style.color.?.b);

    var warning_style = ui.style.PaintStyle{};
    applyFlagPaint(&warning_style, CellFlag.diagnostic_warning, null, false);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, warning_style.underline_style);

    var info_style = ui.style.PaintStyle{};
    applyFlagPaint(&info_style, CellFlag.diagnostic_info, null, false);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, info_style.underline_style);

    var hint_style = ui.style.PaintStyle{};
    applyFlagPaint(&hint_style, CellFlag.diagnostic_hint, null, false);
    try std.testing.expectEqual(ui.UnderlineStyle.dotted, hint_style.underline_style);

    var unnecessary_style = ui.style.PaintStyle{};
    applyFlagPaint(&unnecessary_style, CellFlag.diagnostic_unnecessary, null, false);
    try std.testing.expect(unnecessary_style.dim == true);
    try std.testing.expect(unnecessary_style.underline == true);
    try std.testing.expectEqual(ui.UnderlineStyle.dashed, unnecessary_style.underline_style);

    var inline_unnecessary_style = ui.style.PaintStyle{};
    applyFlagPaint(&inline_unnecessary_style, CellFlag.diagnostic_inline_unnecessary, null, false);
    try std.testing.expect(inline_unnecessary_style.dim == true);
    try std.testing.expect(inline_unnecessary_style.underline != true);

    var deprecated_style = ui.style.PaintStyle{};
    applyFlagPaint(&deprecated_style, CellFlag.diagnostic_deprecated, null, false);
    try std.testing.expect(deprecated_style.strikethrough == true);
    try std.testing.expect(deprecated_style.underline != true);
}

test "view: selection fallbacks match the upstream registry defaults" {
    const dark = selectionFallback(.DARK);
    try std.testing.expectEqualSlices(u8, &selection_background_dark, &dark.background);
    try std.testing.expect(dark.foreground == null);

    const light = selectionFallback(.LIGHT);
    try std.testing.expectEqualSlices(u8, &selection_background_light, &light.background);
    try std.testing.expect(light.foreground == null);

    const hc_dark = selectionFallback(.HIGH_CONTRAST_DARK);
    try std.testing.expectEqualSlices(u8, &selection_background_hc_dark, &hc_dark.background);
    try std.testing.expectEqualSlices(u8, &selection_foreground_hc_dark, &hc_dark.foreground.?);

    const hc_light = selectionFallback(.HIGH_CONTRAST_LIGHT);
    try std.testing.expectEqualSlices(u8, &selection_background_hc_light, &hc_light.background);
    try std.testing.expectEqualSlices(u8, &selection_foreground_hc_light, &hc_light.foreground.?);
}

test "view: selection paint replaces reverse video and stays below decorations" {
    var style = ui.style.PaintStyle{};
    applyFlagPaint(&style, CellFlag.selected, null, false);
    try std.testing.expect(style.reverse != true);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        ui.cell.packColor(style.background.?),
    );
    // The fallback foreground composited 30% toward the selection background.
    try std.testing.expectEqual(@as(u8, 154), style.color.?.r);
    try std.testing.expectEqual(@as(u8, 167), style.color.?.g);
    try std.testing.expectEqual(@as(u8, 179), style.color.?.b);

    // `SelectionsOverlay` is added before `DecorationsOverlay`, so a find match
    // is painted over the selection. Without a palette there is no alpha to
    // resolve and the fallback is opaque, so the selection keeps the cell
    // instead of disappearing under the fallback color.
    var combined = ui.style.PaintStyle{};
    applyFlagPaint(&combined, CellFlag.selected | CellFlag.find_match, null, false);
    try std.testing.expectEqual(
        ui.cell.packColor(color(selection_background_dark)),
        ui.cell.packColor(combined.background.?),
    );
}

test "view: marker error ranges paint a curly underline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var marker_service = MarkerService.init(allocator);
    defer marker_service.deinit();
    const marker_decorations = try MarkerDecorationsService.init(allocator, &marker_service);
    defer marker_decorations.deinit();

    const editor = try editor_all.createFromText(allocator, io, "{\"a\": 1}", "broken.json", 24, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.attachLanguageServices(null, &marker_service, marker_decorations);

    var resource = try markers_mod.Resource.fromUri(allocator, editor.model.uri());
    defer resource.deinit(allocator);
    try marker_service.changeOne("json", resource, &.{
        .{
            .message = "unexpected token",
            .severity = markers_mod.MarkerSeverity.Error,
            .start_line_number = 1,
            .start_column = 1,
            .end_line_number = 1,
            .end_column = 5,
        },
    }, null);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    var col: usize = 0;
    while (col < 4) : (col += 1) {
        const attrs = grid.attrs[grid.index(gutter + col, 0)];
        try std.testing.expect((attrs & ui.cell.Attr.underline) != 0);
        try std.testing.expectEqual(ui.UnderlineStyle.curly, ui.cell.underlineStyleOf(attrs));
    }
    try std.testing.expect((grid.attrs[grid.index(gutter + 4, 0)] & ui.cell.Attr.underline) == 0);
}

test "View: block decorations paint a bordered range under the text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree\nfour", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("block", .AlwaysGrowsWhenTypingAtEdges);
    options.blockClassName = "movedModified";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 3, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 63);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 1), view.block_nodes.items.len);
    const node = view.block_nodes.items[0];
    try std.testing.expect(node.hasClass(editor_css.block_decorations.Class.block_decorations_block));
    const style = node.style();
    try std.testing.expect(style.border_color != null);
    try std.testing.expectEqual(@as(f64, 1), style.border.?.top.?);
    try std.testing.expectEqual(@as(f64, 1), style.border.?.left.?);
    try std.testing.expectEqual(@as(f64, 1), style.border.?.right.?);
    try std.testing.expectEqual(@as(f64, 1), style.border.?.bottom.?);

    const box = view.surface.box_tree.find(node) orelse return error.MissingBox;
    try std.testing.expectEqual(@as(f64, @floatFromInt(editor.gutterWidth())), box.rect.floatX());

    // The next frame updates the retained block node instead of recreating it.
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(node, view.block_nodes.items[0]);
    // Line 2 starts at view row 1 and the range covers two rows.
    try std.testing.expectEqual(@as(f64, 1), box.rect.floatY());
    try std.testing.expectEqual(@as(f64, 2), box.rect.floatH());
    try std.testing.expectEqual(@as(u8, 139), style.border_color.?.r);
    try std.testing.expectEqual(@as(u8, 139), style.border_color.?.g);
    try std.testing.expectEqual(@as(u8, 139), style.border_color.?.b);
}

test "View: glyph margin paints a themed glyph and reports the gutter target" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("glyph", .AlwaysGrowsWhenTypingAtEdges);
    options.glyphMarginClassName = "glyph-error";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 2, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 64);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 1), editor.gutterGlyphWidth());
    try std.testing.expectEqual(@as(usize, 7), editor.gutterWidth());
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x25CF), grid.cluster[grid.index(0, 1)]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 241, .g = 76, .b = 76 }), grid.fg[grid.index(0, 1)]);

    const target = try view.mouseTargetAt(0, 1);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_glyph_margin, target.type);
}

test "View: glyph margin compacts multiple lanes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var left = ModelDecorationOptions.init("left-glyph", .AlwaysGrowsWhenTypingAtEdges);
    left.glyphMarginClassName = "glyph-error";
    left.glyphMargin = .{ .position = .Left, .persistLane = false };
    var right = ModelDecorationOptions.init("right-glyph", .AlwaysGrowsWhenTypingAtEdges);
    right.glyphMarginClassName = "glyph-warning";
    right.glyphMargin = .{ .position = .Right, .persistLane = false };
    var center = ModelDecorationOptions.init("center-glyph", .AlwaysGrowsWhenTypingAtEdges);
    center.glyphMarginClassName = "glyph-info";
    center.glyphMargin = .{ .position = .Center, .persistLane = false };
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 2, 1), .options = &left },
        .{ .range = Range.init(2, 1, 2, 1), .options = &right },
        .{ .range = Range.init(3, 1, 3, 1), .options = &center },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 65);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expectEqual(@as(usize, 2), editor.gutterGlyphWidth());
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x25CF), grid.cluster[grid.index(0, 1)]);
    try std.testing.expectEqual(@as(u32, 0x25B2), grid.cluster[grid.index(1, 1)]);
    // Line 3 only has the center lane, so compaction puts it in the first cell.
    try std.testing.expectEqual(@as(u32, 0x25CF), grid.cluster[grid.index(0, 2)]);
    try std.testing.expect(grid.cluster[grid.index(1, 2)] != 0x25CF);
}

test "View: glyph margin widgets win equal-z decorations and route mouse in model lanes" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "one long line one long line one long line\ntwo\nthree", "test.txt", 18, 12);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var right = ModelDecorationOptions.init("right-glyph", .AlwaysGrowsWhenTypingAtEdges);
    right.glyphMarginClassName = "glyph-warning";
    right.glyphMargin = .{ .position = .Right, .persistLane = false };
    right.zIndex = 50;
    var left = ModelDecorationOptions.init("left-glyph", .AlwaysGrowsWhenTypingAtEdges);
    left.glyphMarginClassName = "glyph-error";
    left.glyphMargin = .{ .position = .Left, .persistLane = false };
    const ids = try editor.model.deltaDecorations(&.{}, &.{ .{ .range = Range.init(2, 1, 2, 1), .options = &right }, .{ .range = Range.init(2, 1, 2, 1), .options = &left } }, 65);
    defer allocator.free(ids);
    const Widget = struct {
        line: usize = 2,
        hits: usize = 0,
        fn id(_: *anyopaque) []const u8 {
            return "widget.test";
        }
        fn position(ptr: *anyopaque) editorBrowser.IGlyphMarginWidgetPosition {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return .{ .range = Range.init(self.line, 1, self.line, 1), .lane = .Right, .zIndex = 50 };
        }
        fn presentation(_: *anyopaque) editorBrowser.IGlyphMarginWidget.Presentation {
            return .{ .codepoint = '→', .color = .{ .r = 200, .g = 200, .b = 200 }, .class_name = "widget-test", .tooltip = "Test action" };
        }
        fn mouse(ptr: *anyopaque, event: *ui.MouseEvent) !bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (event.button != .left) return false;
            if (event.kind == .up) self.hits += 1;
            return event.kind == .down or event.kind == .up;
        }
        fn interface(self: *@This()) editorBrowser.IGlyphMarginWidget {
            return .{ .context = self, .get_id = id, .get_position = position, .get_presentation = presentation, .handle_mouse = mouse };
        }
    };
    var widget: Widget = .{};
    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.setWordWrapOverride(.on);
    try view.terminal_view_host.addGlyphMarginWidget(widget.interface());
    defer view.terminal_view_host.removeGlyphMarginWidget("widget.test");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 2), editor.gutterGlyphWidth());
    const row = editor.visibleRowOfViewLine(editor.viewPositionOfModelPosition(.{ .lineNumber = 2, .column = 1 }).lineNumber).?;
    try std.testing.expect(row > 1);
    try std.testing.expectEqual(@as(u32, '→'), view.surface.grid().cluster[view.surface.grid().index(1, row)]);
    try std.testing.expectEqual(ui.Pointer.pointer, try view.pointerAt(1, row));
    var event: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 1, .y = row };
    try std.testing.expect(try view.dispatchMouse(&event));
    event.kind = .up;
    try std.testing.expect(try view.dispatchMouse(&event));
    try std.testing.expectEqual(@as(usize, 1), widget.hits);
    event.kind = .down;
    try std.testing.expect(try view.dispatchMouse(&event));
    event.kind = .up;
    event.x = editor.gutterWidth() + 1;
    _ = try view.dispatchMouse(&event);
    event.x = 1;
    _ = try view.dispatchMouse(&event);
    try std.testing.expectEqual(@as(usize, 1), widget.hits);
    widget.line = 3;
    view.terminal_view_host.layoutGlyphMarginWidget(widget.interface());
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(u32, 0x25B2), view.surface.grid().cluster[view.surface.grid().index(1, row)]);
    const next_row = editor.visibleRowOfViewLine(editor.viewPositionOfModelPosition(.{ .lineNumber = 3, .column = 1 }).lineNumber).?;
    try std.testing.expectEqual(@as(u32, '→'), view.surface.grid().cluster[view.surface.grid().index(0, next_row)]);
    view.terminal_view_host.removeGlyphMarginWidget("widget.test");
    try view.renderAnsi(&out.writer);
    try std.testing.expect(view.surface.grid().cluster[view.surface.grid().index(0, next_row)] != '→');
}

test "View: collapsed end-of-line markers paint an underline cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abc\n", "broken.js", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("squiggly-error", .AlwaysGrowsWhenTypingAtEdges);
    options.className = "squiggly-error";
    options.showIfCollapsed = true;
    const deltas = [_]ModelDeltaDecoration{
        // Just past the last character of a non-empty line.
        .{ .range = Range.init(1, 4, 1, 4), .options = &options },
        // An empty last line, the shape a missing-closing-brace diagnostic has.
        .{ .range = Range.init(2, 1, 2, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 0);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const past_text = grid.attrs[grid.index(gutter + 3, 0)];
    try std.testing.expect((past_text & ui.cell.Attr.underline) != 0);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, ui.cell.underlineStyleOf(past_text));
    const empty_line = grid.attrs[grid.index(gutter, 1)];
    try std.testing.expect((empty_line & ui.cell.Attr.underline) != 0);
    try std.testing.expectEqual(ui.UnderlineStyle.curly, ui.cell.underlineStyleOf(empty_line));
}

test "View: init, paint and invalidate batch renders" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "a\nb", "test.txt", 20, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    try std.testing.expectEqual(@as(usize, 0), view.renderCount());
    try view.paint();
    try std.testing.expectEqual(@as(usize, 1), view.renderCount());
    try view.paint();
    try std.testing.expectEqual(@as(usize, 1), view.renderCount());

    view.invalidate();
    try std.testing.expect(view.needsRender());
    try view.paint();
    try std.testing.expectEqual(@as(usize, 2), view.renderCount());
    try std.testing.expect(!view.needsRender());
}

test "View: has no terminal-only rebuild or resize method" {
    try std.testing.expect(!@hasDecl(View, "rebuild"));
    try std.testing.expect(!@hasDecl(View, "resize"));
    try std.testing.expect(@hasDecl(View, "render"));
}

test "View: viewport change resizes in place and retains chrome roots" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "alpha\nbeta", "test.txt", 20, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    try view.paint();
    const root_before = view.root_node.?;
    const content_before = view.content_root.?;
    const gutter_before = view.gutter_root.?;
    const scrollbar_before = view.scrollbar_root.?;
    const status_before = view.status_root.?;

    editor.setViewport(30, 8);
    view.invalidate();
    try view.paint();

    try std.testing.expectEqual(@as(usize, 30), view.surface.document().cols);
    try std.testing.expectEqual(@as(usize, 8), view.surface.document().rows);
    try std.testing.expect(view.root_node.? == root_before);
    try std.testing.expect(view.content_root.? == content_before);
    try std.testing.expect(view.gutter_root.? == gutter_before);
    try std.testing.expect(view.scrollbar_root.? == scrollbar_before);
    try std.testing.expect(view.status_root.? == status_before);

    const row = try view.grid().rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "alpha") != null);
}

test "View: diff line backgrounds and filler rows composite over the dark theme" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var insert_options = ModelDecorationOptions.init("line-insert", .AlwaysGrowsWhenTypingAtEdges);
    insert_options.className = "line-insert";
    insert_options.isWholeLine = true;
    var filler_options = ModelDecorationOptions.init("diff-filler", .AlwaysGrowsWhenTypingAtEdges);
    filler_options.className = "diff-filler";
    filler_options.isWholeLine = true;
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(1, 1, 1, 1), .options = &insert_options },
        .{ .range = Range.init(2, 1, 2, 1), .options = &filler_options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 60);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(color(diff_insert_line_background)),
        grid.bg[grid.index(gutter, 0)],
    );
    try std.testing.expectEqual(
        ui.cell.packColor(color(diff_filler_background)),
        grid.bg[grid.index(gutter, 1)],
    );
    // The third row keeps the plain editor background (no value).
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(gutter, 2)]);
    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "diff-custom", &.{
        .{ "editor.background", "#ffffff" },
        .{ "diffEditor.insertedLineBackground", "#123456" },
        .{ "diffEditor.diagonalFill", "#abcdef" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    view.setThemeColors(palette.interface());
    try view.renderAnsi(&out.writer);
    const themed_grid = view.surface.grid();
    try std.testing.expectEqual(ui.cell.packColor(color(.{ 0x12, 0x34, 0x56 })), themed_grid.bg[themed_grid.index(gutter, 0)]);
    try std.testing.expectEqual(ui.cell.packColor(color(.{ 0xab, 0xcd, 0xef })), themed_grid.bg[themed_grid.index(gutter, 1)]);
}

test "View: extension-authored translucent background preserves text and clears with range" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "abcd\nsecond", "test.go", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.setCursorPosition(Position.init(2, 1));
    var options = ModelDecorationOptions.init("extension coverage", .NeverGrowsWhenTypingAtEdges);
    options.className = "extension-coverage";
    options.terminal_background = .{ .r = 64, .g = 128, .b = 128, .a = 0.5 };
    const ids = try editor.model.deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 2, 1, 4), .options = &options }}, 60);
    defer allocator.free(ids);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    const tint = ui.cell.packColor(color(.{ 47, 79, 79 }));
    try std.testing.expectEqual(tint, grid.bg[grid.index(gutter + 1, 0)]);
    try std.testing.expectEqual(tint, grid.bg[grid.index(gutter + 2, 0)]);
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(gutter + 3, 0)]);
    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "abcd") != null);
    const removed = try editor.model.deltaDecorations(ids, &.{}, 60);
    defer allocator.free(removed);
    try view.renderAnsi(&out.writer);
    const after = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0), after.bg[after.index(gutter + 1, 0)]);
}

test "View: char-insert and char-delete inline classes paint cell backgrounds" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcd\nsecond", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("char-insert", .AlwaysGrowsWhenTypingAtEdges);
    options.className = "char-insert";
    options.inlineClassName = "char-insert";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(1, 2, 1, 3), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 61);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const gutter = editor.gutterWidth();
    try std.testing.expectEqual(
        ui.cell.packColor(color(diff_insert_char_background)),
        grid.bg[grid.index(gutter + 1, 0)],
    );
    // The neighbouring character keeps the plain background (the current line
    // itself carries the cursor-line highlight).
    try std.testing.expectEqual(@as(u32, 0), grid.bg[grid.index(gutter, 1)]);
}

test "View: char-insert fills the rest of a continuing row but not the final row" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "abcd\nsecond", "test.txt", 20, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var options = @import("../vs/editor/browser/widget/diffEditor/registrations.contribution.zig").diffAddDecoration;
    const deltas = [_]ModelDeltaDecoration{.{ .range = Range.init(1, 2, 2, 3), .options = &options }};
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 61);
    defer allocator.free(ids);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.paint();
    const grid = view.grid();
    const gutter = editor.gutterWidth();
    const expected = ui.cell.packColor(color(diff_insert_char_background));
    try std.testing.expectEqual(expected, grid.bg[grid.index(gutter + 1, 0)]);
    try std.testing.expectEqual(expected, grid.bg[grid.index(gutter + 8, 0)]);
    try std.testing.expect(grid.bg[grid.index(gutter, 0)] != expected);
    try std.testing.expectEqual(expected, grid.bg[grid.index(gutter + 1, 1)]);
    try std.testing.expect(grid.bg[grid.index(gutter + 3, 1)] != expected);
    try std.testing.expect(grid.bg[grid.index(gutter + 8, 1)] != expected);
}

test "View: quick-diff gutter marker" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree\nfour\nfive", "test.txt", 40, 7);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setLineDecorationsWidth(1);

    var options = ModelDecorationOptions.init("dirty-diff-added", .AlwaysGrowsWhenTypingAtEdges);
    options.linesDecorationsClassName = "dirty-diff-glyph dirty-diff-added primary";
    options.isWholeLine = true;
    var modified = options;
    modified.linesDecorationsClassName = "dirty-diff-glyph dirty-diff-modified primary pattern";
    var deleted = options;
    deleted.linesDecorationsClassName = "dirty-diff-glyph dirty-diff-deleted primary";
    deleted.isWholeLine = false;
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 3, 1), .options = &options },
        .{ .range = Range.init(4, 1, 4, 1), .options = &modified },
        .{ .range = Range.init(5, 5, 5, 5), .options = &deleted },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 62);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(usize, 7), editor.gutterWidth());
    try std.testing.expectEqual(@as(usize, 5), editor.foldCellColumn());
    try std.testing.expectEqual(@as(usize, 6), editor.quickDiffCellColumn());
    const col = editor.quickDiffCellColumn();
    try std.testing.expect(grid.cluster[grid.index(col, 0)] != '▌');
    for (1..4) |row| {
        try std.testing.expectEqual(@as(u32, '▌'), grid.cluster[grid.index(col, row)]);
    }
    try std.testing.expect(grid.fg[grid.index(col, 2)] != grid.fg[grid.index(col, 3)]);
    try std.testing.expectEqual(@as(u32, '▸'), grid.cluster[grid.index(col, 4)]);
    const row1 = try rowText(view, allocator, 1);
    defer allocator.free(row1);
    // The number and fold cells still line up before the marker cell.
    try std.testing.expect(std.mem.indexOf(u8, row1, "2") != null);
}

test "View: fold control sits before the quick-diff cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        8,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setLineDecorationsWidth(1);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    editor.refreshFoldingIfDirty();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    var hover = testMouse(.move, editor.foldCellColumn(), 0);
    _ = try view.dispatchMouse(&hover);
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(u32, '▾'), grid.cluster[grid.index(editor.foldCellColumn(), 0)]);
    var down = testMouse(.down, editor.foldCellColumn(), 0);
    try std.testing.expect(try view.dispatchMouse(&down));
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());

    // Clicking the quick-diff marker cell does not toggle the fold.
    var marker_click = testMouse(.down, editor.quickDiffCellColumn(), 0);
    _ = try view.dispatchMouse(&marker_click);
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());
}

test "View: gutter-only line highlight paints the margin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.terminal_view_host.options.set(.renderLineHighlight, .gutter);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderLineHighlight)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    try std.testing.expect(view.terminal_view_host.currentLineMargin().renderedLine(1).?.in_margin);
    const grid = view.surface.grid();
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 40, .g = 40, .b = 40 }), grid.bg[grid.index(0, 0)]);
    try std.testing.expect(grid.bg[grid.index(editor.gutterWidth(), 0)] != ui.cell.packColor(.{ .r = 40, .g = 40, .b = 40 }));
}

test "View: margin decorations paint the gutter row" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("insert-margin", .AlwaysGrowsWhenTypingAtEdges);
    options.marginClassName = "gutter-insert";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 2, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 66);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.terminal_view_host.viewRef().marginPart().setTheme(.{ .diff_inserted_background = .{ .r = 72, .g = 126, .b = 2 } });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    try std.testing.expectEqual(
        ui.cell.packColor(.{ .r = 72, .g = 126, .b = 2 }),
        grid.bg[grid.index(0, 1)],
    );
}

test "View: line decoration classes paint the marker cell" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree", "test.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var options = ModelDecorationOptions.init("insert-line", .AlwaysGrowsWhenTypingAtEdges);
    options.linesDecorationsClassName = "insert-sign";
    const deltas = [_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 2, 1), .options = &options },
    };
    const ids = try editor.model.deltaDecorations(&.{}, &deltas, 67);
    defer allocator.free(ids);

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(usize, 1), editor.lineDecorationsWidth());
    try std.testing.expectEqual(@as(u32, '+'), grid.cluster[grid.index(editor.gutterWidth() - 1, 1)]);
    try std.testing.expectEqual(ui.cell.packColor(.{ .r = 72, .g = 126, .b = 2 }), grid.fg[grid.index(editor.gutterWidth() - 1, 1)]);

    const removed = try editor.model.deltaDecorations(ids, &.{}, 68);
    defer allocator.free(removed);
    view.invalidate();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 0), editor.lineDecorationsWidth());
}

test "View: focus-only line highlight follows forwarded focus" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.terminal_view_host.options.set(.renderLineHighlight, .line);
    view.terminal_view_host.options.set(.renderLineHighlightOnlyWhenFocus, true);
    const option_count = @typeInfo(editor_options.EditorOption).@"enum".field_names.len;
    var changed: [option_count]bool = @splat(false);
    changed[@backingInt(editor_options.EditorOption.renderLineHighlight)] = true;
    changed[@backingInt(editor_options.EditorOption.renderLineHighlightOnlyWhenFocus)] = true;
    const event = view_events.ViewConfigurationChangedEvent.init(
        editor_options.ConfigurationChangedEvent.init(&changed),
    );
    view.terminal_view_host.editor.emitViewEvent(.{ .ViewConfigurationChanged = event });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expect(view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)] !=
        ui.cell.packColor(color(current_line_background)));

    _ = view.setFocused(true);
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(
        ui.cell.packColor(color(current_line_background)),
        view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)],
    );

    _ = view.setFocused(false);
    try view.renderAnsi(&out.writer);
    try std.testing.expect(view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)] !=
        ui.cell.packColor(color(current_line_background)));
}

test "View: rulers paint a guide column" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 40, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    view.terminal_view_host.options.set(.rulers, &.{
        .{ .column = 10, .color = null },
    });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const col = editor.gutterWidth() + 10 - 1;
    try std.testing.expectEqual(@as(u32, 0x2502), grid.cluster[grid.index(col, 0)]);
}

test "View: scroll decoration shadows the first row" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const shadow = ui.cell.packColor(.{ .r = 0, .g = 0, .b = 0 });
    try std.testing.expect(view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)] != shadow);

    _ = editor.scrollViewLines(3);
    view.invalidate();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(shadow, view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth(), 0)]);
}

test "View: glyph hover contribution renders all lane messages and line number messages after the shared deadline" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo\nthree\nfour\nfive\nsix\nseven", "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var options = ModelDecorationOptions.init("glyph-tip", .AlwaysGrowsWhenTypingAtEdges);
    options.glyphMarginClassName = "glyph-error";
    options.glyphMarginHoverMessage = &.{ "glyph message", "**second row**" };
    options.lineNumberHoverMessage = &.{"line number message"};
    const ids = try editor.model.deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 1), .options = &options }}, 69);
    defer allocator.free(ids);
    const handle = try View.createHandle(allocator, editor);
    const view = View.nativeView(handle);
    defer view.deinit();
    var registry = @import("../vs/platform/theme/common/colorUtils.zig").ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try @import("../vs/workbench/services/themes/common/colorThemeData.zig").ColorThemeData.createUnloadedTheme(allocator, &registry, "hover-theme", &.{
        .{ "editorHoverWidget.background", "#123456" },
        .{ "editorHoverWidget.foreground", "#abcdef" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    view.setThemeColors(palette.interface());
    const controller = try @import("../vs/editor/contrib/hover/browser/glyphHoverController.zig").GlyphHoverController.getOrCreate(editor, handle, .{ .delay = 4 });
    defer controller.unbindHost();
    controller.setTheme(theme_colors_mod.ThemeColors.hoverTheme(&palette), null);
    var queue: @import("../vs/base/common/windowDispatch.zig").Queue = .{ .io = io };
    controller.attachWindow(&queue);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const target = try view.mouseTargetAt(0, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_glyph_margin, target.type);
    try std.testing.expectEqual(@as(?@import("../vs/editor/common/model.zig").GlyphMarginLane, .Center), target.detail.?.glyph_margin.glyphMarginLane);
    controller.onMouseMove(.{ .target = target, .x = 0, .y = 0 });
    const widget = controller.widget.?;
    try std.testing.expect(!widget.visible);
    for (0..4) |_| {
        if (widget.timer.pending) |pending| _ = queue.dispatch(pending.deadline_ms);
    }
    try std.testing.expect(widget.visible);
    try view.renderAnsi(&out.writer);
    var found = false;
    var second = false;
    var themed = false;
    for (0..view.surface.grid().rows) |row| {
        const text = try view.surface.grid().rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "glyph message")) |_| {
            found = true;
            const grid = view.surface.grid();
            for (0..grid.cols) |col| {
                const index = grid.index(col, row);
                if (grid.bg[index] == ui.cell.packColor(.{ .r = 0x12, .g = 0x34, .b = 0x56 }) and grid.fg[index] == ui.cell.packColor(.{ .r = 0xab, .g = 0xcd, .b = 0xef })) themed = true;
            }
        }
        second = second or std.mem.indexOf(u8, text, "second row") != null;
    }
    if (!found or !second) {
        std.debug.print("glyph hover geometry {d}x{d}, {d} content rows, {d} visible rows, {d} messages\n", .{ widget.width_cells, widget.height_cells, widget.content_rows, widget.visible_rows, widget.contents.len });
        for (0..view.surface.grid().rows) |row| {
            const text = try view.surface.grid().rowText(allocator, row);
            defer allocator.free(text);
            std.debug.print("{s}\n", .{text});
        }
    }
    try std.testing.expect(found and second and themed);
    controller.hideGlyphHover();
    const line_target = try view.mouseTargetAt(editor.gutterGlyphWidth(), 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.gutter_line_numbers, line_target.type);
    controller.onMouseMove(.{ .target = line_target, .x = editor.gutterGlyphWidth(), .y = 0 });
    for (0..4) |_| {
        if (widget.timer.pending) |pending| _ = queue.dispatch(pending.deadline_ms);
    }
    try std.testing.expect(widget.visible);
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(editor.gutterGlyphWidth() + editor.gutterNumberWidth(), widget.left);
    _ = editor.scrollViewLines(2);
    try std.testing.expect(!widget.visible);
}

test "View: top inset reserves rows above the text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one\ntwo", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setTopInset(1);
    // The view and editor inset owners stay synchronized (T5).
    try std.testing.expectEqual(@as(usize, 1), editor.top_inset_rows);
    try std.testing.expectEqual(@as(usize, 1), view.top_inset_rows);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0), grid.cluster[grid.index(editor.gutterWidth() + 1, 0)]);
    try std.testing.expectEqual(@as(u32, 'o'), grid.cluster[grid.index(editor.gutterWidth(), 1)]);
    const zone_target = try view.mouseTargetAt(editor.gutterWidth() + 1, 0);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_empty, zone_target.type);
    const text_target = try view.mouseTargetAt(editor.gutterWidth() + 1, 1);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.content_text, text_target.type);
}

test "View: fallback status row right-aligns the right text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "one", "test.txt", 20, 3);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    view.setStatusText("left", "R");
    try view.setStatusBarVisible(true);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const grid = view.surface.grid();
    const row = view.surface.grid().rows - 1;
    try std.testing.expectEqual(@as(u32, 'R'), grid.cluster[grid.index(editor.screen_width - 1, row)]);
}

test "View: bracket colorization follows a line insertion above the pair" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    const editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "plain\n[ ]\nplain", "test.zig", 30, 6, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    try editor.setLanguage("zig");
    try editor.setCursorPosition(Position.init(1, 1));

    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const level0 = dark_bracket_highlight_colors[0];
    var grid = view.surface.grid();
    var open = ui.cell.unpackColor(grid.fg[grid.index(gutter, 1)]);
    try std.testing.expectEqual(level0[0], open.r);

    // A new line above the pair shifts it down; the colorization has to follow
    // the reused AST node instead of staying on its pre-edit row.
    try editor.typeCharacter("\n");
    try view.refresh();
    try view.renderAnsi(&out.writer);
    grid = view.surface.grid();
    const plain = ui.cell.unpackColor(grid.fg[grid.index(gutter, 1)]);
    try std.testing.expect(!(plain.r == level0[0] and plain.g == level0[1] and plain.b == level0[2]));
    open = ui.cell.unpackColor(grid.fg[grid.index(gutter, 2)]);
    try std.testing.expectEqual(level0[0], open.r);
    try std.testing.expectEqual(level0[1], open.g);
    try std.testing.expectEqual(level0[2], open.b);
}

test "View: ghost text starts at the caret, clips at the edge and leaves the buffer intact" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "éx", "test.txt", 30, 7);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 4));
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 4), "éxabcdefg"));
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "éxabcdefg") != null);
    var line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("éx", line.items);
    view.ghost_text.clear();
    try std.testing.expect(!try view.ghost_text.accept());
}

test "View: multi-line ghost text uses an additional-lines view zone" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "f()", "test.py", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 3));
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 4), "f(a,\nb,\nc)"));
    try view.refresh();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const row0 = try grid.rowText(allocator, 0);
    defer allocator.free(row0);
    try std.testing.expect(std.mem.indexOf(u8, row0, "f(a,)") != null);
    const row1 = try grid.rowText(allocator, 1);
    defer allocator.free(row1);
    try std.testing.expect(std.mem.indexOf(u8, row1, "b,") != null);
    view.ghost_text.clear();
}

test "View: inline completion displays the projected suffix and accepts the provider range" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "f() + 1", "test.py", 42, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 3));
    try std.testing.expect(try view.ghost_text.show(Range.init(1, 1, 1, 4), "f(value)"));
    try view.refresh();
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    const grid = view.surface.grid();
    const row = try grid.rowText(allocator, 0);
    defer allocator.free(row);
    try std.testing.expect(std.mem.indexOf(u8, row, "f(value) + 1") != null);
    try std.testing.expect(try view.ghost_text.accept());
    const value = try editor.model.getLineContent(1);
    defer value.deinit();
    try std.testing.expectEqualStrings("f(value) + 1", value.items);
}

test "View: inline edit shows its target range, jumps there and accepts the full proposal" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "one two", "test.txt", 30, 4);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try editor.setCursorPosition(Position.init(1, 1));
    try std.testing.expect(try view.ghost_text.showEdit(Range.init(1, 5, 1, 8), "three"));
    try std.testing.expect(view.ghost_text.isVisible());
    try std.testing.expect(view.ghost_text.mode == .edit);
    try view.refresh();
    const entries = view.terminal_view_host.viewRef().contentWidgets().entries.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    // The edit is anchored at the target range, not at the cursor.
    try std.testing.expectEqual(@as(usize, 0), entries[0].top);
    try std.testing.expectEqual(editor.gutterWidth() + 4, entries[0].left);

    try std.testing.expect(try view.ghost_text.jump());
    try std.testing.expectEqual(@as(usize, 5), editor.modelCursorPosition().column);
    try std.testing.expect(try view.ghost_text.accept());
    var line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("one three", line.items);
}

test "View: embedded editor releases its mounted document before view-zone clipping and reset" {
    const a = std.testing.allocator;
    const parent_editor = try editor_all.createFromText(a, std.testing.io, "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve", "parent.txt", 60, 5);
    defer {
        parent_editor.deinit();
        a.destroy(parent_editor);
    }
    const parent = try View.init(a, parent_editor);
    defer parent.deinit();
    const child_editor = try editor_all.createFromText(a, std.testing.io, "embedded content", "child.txt", 40, 2);
    defer {
        child_editor.deinit();
        a.destroy(child_editor);
    }
    const child = try View.init(a, child_editor);
    defer child.deinit();
    const State = struct {
        parent: *View,
        child: *View,
        removed: usize = 0,
        id: ?[]const u8 = null,
        fn build(context: ?*anyopaque, doc: *ui.Document, info: editorBrowser.IViewZone.RenderInfo) !*ui.Node {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            const root = try doc.createElement(.div);
            try root.setStyle(.{ .width = .{ .percent = 100 }, .height = .{ .percent = 100 } });
            const mount = self.parent.surfaceContext();
            self.child.editor.setViewport(info.width, info.height);
            try self.child.mountInto(root, mount.x + info.left, mount.y + @as(usize, @intFromFloat(@max(0, info.viewport_top))), 0);
            try self.child.paint();
            return root;
        }
        fn beforeRemove(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.removed += 1;
            self.child.unmountSurface();
        }
        fn add(self: *@This(), accessor: editorBrowser.IViewZoneChangeAccessor) !void {
            self.id = try accessor.addZone(.{ .after_line_number = 1, .height_in_lines = 2, .context = self, .build = build, .on_before_node_removed = beforeRemove });
        }
        fn remove(self: *@This(), accessor: editorBrowser.IViewZoneChangeAccessor) !void {
            if (self.id) |id| try accessor.removeZone(id);
            self.id = null;
        }
    };
    var state: State = .{ .parent = parent, .child = child };
    _ = try parent.viewZones().changeViewZones(&state, State.add);
    defer _ = parent.viewZones().changeViewZones(&state, State.remove) catch {};
    try parent.paint();
    try std.testing.expect(child.isMounted());
    try std.testing.expectEqual(@as(usize, 0), state.removed);
    _ = parent_editor.setScrollTop(8);
    try parent.paint();
    try std.testing.expect(!child.isMounted());
    try std.testing.expect(child.root_node == null);
    try std.testing.expectEqual(@as(usize, 1), state.removed);
    _ = parent_editor.setScrollTop(0);
    try parent.paint();
    try std.testing.expect(child.isMounted());
    parent.setThemeColors(null);
    try parent.paint();
    try std.testing.expect(child.isMounted());
    try std.testing.expectEqual(@as(usize, 2), state.removed);
    _ = try parent.viewZones().changeViewZones(&state, State.remove);
    try std.testing.expect(!child.isMounted());
    try std.testing.expectEqual(@as(usize, 3), state.removed);
    try parent.paint();
}

test "View: horizontal scrollbar paints and scrolls the edit area without moving the caret" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\nline two\nline three\nline four\nline five", "horizontal.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .Same, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);
    try std.testing.expectEqual(@as(usize, 1), editor.horizontalScrollbarHeight());
    try std.testing.expectEqual(@as(usize, 4), editor.textHeight());
    const gutter = editor.gutterWidth();
    const right = editor.textAreaRight();
    const row = editor.textHeight();
    const cursor = editor.modelCursorPosition();
    const bar = view.terminal_view_host.viewRef().scrollbarPart();
    const track = bar.horizontal_track.?;
    const thumb_color = ui.cell.packColor(color(scrollbar_thumb_color));
    const grid = view.surface.grid();
    // The strip paints the lower half block instead of filling the cell row.
    try std.testing.expectEqual(@as(u32, 0x2584), grid.cluster[grid.index(gutter, row)]);
    try std.testing.expectEqual(thumb_color, grid.fg[grid.index(gutter, row)]);
    try std.testing.expectEqual(@as(u32, 0x2584), grid.cluster[grid.index(right - 1, row)]);
    try std.testing.expect(grid.fg[grid.index(right - 1, row)] != thumb_color);
    try std.testing.expectEqual(editorBrowser.MouseTargetType.scrollbar, (try view.mouseTargetAt(gutter, row)).type);

    var press = testMouse(.down, gutter, row);
    _ = try view.dispatchMouse(&press);
    var drag = testMouse(.move, right - 1, row);
    _ = try view.dispatchMouse(&drag);
    var release = testMouse(.up, right - 1, row);
    _ = try view.dispatchMouse(&release);
    try std.testing.expectEqual(editor.maxScrollLeft(), editor.scrollLeft());
    try std.testing.expectEqual(cursor, editor.modelCursorPosition());
    try view.refresh();
    try view.renderAnsi(&out.writer);
    try std.testing.expect(bar.horizontal_track.? == track);
    const scrolled = view.surface.grid();
    try std.testing.expectEqual(@as(u32, 0x2584), scrolled.cluster[scrolled.index(gutter, row)]);
    try std.testing.expectEqual(ui.cell.packColor(bar.theme.track), scrolled.fg[scrolled.index(gutter, row)]);
    try std.testing.expectEqual(@as(u32, 0x2584), scrolled.cluster[scrolled.index(right - 1, row)]);
    try std.testing.expectEqual(ui.cell.packColor(bar.theme.thumb_hover), scrolled.fg[scrolled.index(right - 1, row)]);

    var jump = testMouse(.down, gutter, row);
    _ = try view.dispatchMouse(&jump);
    try std.testing.expectEqual(@as(usize, 0), editor.scrollLeft());
    var up = testMouse(.up, gutter, row);
    _ = try view.dispatchMouse(&up);
    editor.setViewport(100, 6);
    try view.refresh();
    try std.testing.expectEqual(@as(usize, 0), editor.horizontalScrollbarHeight());
    try std.testing.expect(bar.horizontal_track == null);
    try std.testing.expectEqual(@as(usize, 5), editor.textHeight());
}

test "View: horizontal wheel reaches the editor scrollable from all edit area targets" {
    const allocator = std.testing.allocator;
    const editor = try editor_all.createFromText(allocator, std.testing.io, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\nline two\nline three\nline four\nline five\nline six", "trackpad.txt", 30, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    editor.setWordWrapOptions(.off, 80, .Same, false);
    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.refresh();
    const gutter = editor.gutterWidth();
    const caret = editor.modelCursorPosition();
    const scroll_row = editor.textHeight();

    // Feed the same SGR wheel reports sent by a terminal for trackpad
    // horizontal motion and Shift+wheel. The entire editor view listens,
    // not only the translated text subtree.
    const cases = [_]struct { code: usize, x: usize, y: usize, expected: usize }{
        .{ .code = 67, .x = gutter + 1, .y = 0, .expected = 3 },
        .{ .code = 67, .x = gutter - 1, .y = 0, .expected = 6 },
        .{ .code = 67, .x = gutter + 1, .y = scroll_row, .expected = 9 },
        .{ .code = 66, .x = gutter + 1, .y = 1, .expected = 6 },
        .{ .code = 69, .x = gutter + 1, .y = 1, .expected = 9 },
        .{ .code = 67, .x = gutter + 1, .y = scroll_row + 1, .expected = 9 },
    };
    for (cases) |sample| {
        const sequence = try std.fmt.allocPrint(allocator, "\x1b[<{d};{d};{d}M", .{ sample.code, sample.x + 1, sample.y + 1 });
        defer allocator.free(sequence);
        var decoded = try ui.input.decode(allocator, sequence);
        defer decoded.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), decoded.items.len);
        var event = decoded.items[0].mouse;
        _ = try view.dispatchMouse(&event);
        try std.testing.expectEqual(sample.expected, editor.scrollLeft());
        try std.testing.expectEqual(@as(usize, 0), editor.scrollTop());
        try std.testing.expectEqual(caret, editor.modelCursorPosition());
    }

    // Predominant-axis filtering and fast scrolling apply to both axes,
    // and never double-scroll through the passive UI viewport.
    view.terminal_view_host.options.set(.mouseWheelScrollSensitivity, 0.5);
    view.terminal_view_host.options.set(.fastScrollSensitivity, 4);
    var mixed = ui.MouseEvent{ .kind = .wheel, .x = gutter + 1, .y = 0, .delta_x = 4, .delta_y = 2, .mods = .{ .alt = true } };
    _ = try view.dispatchMouse(&mixed);
    try std.testing.expectEqual(@as(usize, 17), editor.scrollLeft());
    try std.testing.expectEqual(@as(usize, 0), editor.scrollTop());
    view.terminal_view_host.options.set(.scrollPredominantAxis, false);
    mixed = .{ .kind = .wheel, .x = gutter + 1, .y = 0, .delta_x = -4, .delta_y = 4 };
    _ = try view.dispatchMouse(&mixed);
    try std.testing.expectEqual(@as(usize, 15), editor.scrollLeft());
    try std.testing.expectEqual(@as(usize, 2), editor.scrollTop());
    try std.testing.expectEqual(caret, editor.modelCursorPosition());
}

test "View: copied ranges flash across wrapped lines only in their originating split" {
    const a = std.testing.allocator;
    var runtime = try ui.WorkerIo.init(a, std.testing.io, .{});
    defer runtime.deinit();
    var window = @import("../vs/base/common/windowDispatch.zig").Queue.initWithWorkerIo(&runtime);
    const editor = try editor_all.createFromText(a, std.testing.io, "abcdefghij", "test.txt", 14, 4);
    defer {
        editor.deinit();
        a.destroy(editor);
    }
    editor.attachWindow(&window);
    const sibling = try Editor.createViewFromEditor(editor, 14, 4);
    defer {
        sibling.deinit();
        a.destroy(sibling);
    }
    const view = try View.init(a, editor);
    defer view.deinit();
    const split = try View.init(a, sibling);
    defer split.deinit();
    editor.flashRanges(&.{Range.init(1, 5, 1, 10)});
    const bg = ui.cell.packColor((ui.SelectionFlash.Colors{}).background);
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    for ([_]*View{ view, split }, 0..) |pane, index| {
        try pane.refresh();
        try pane.renderAnsi(&output.writer);
        const grid = pane.surface.grid();
        const gutter = pane.editor.gutterWidth();
        try std.testing.expectEqual(index == 0, grid.bg[grid.index(gutter + 4, 0)] == bg);
        try std.testing.expectEqual(index == 0, grid.bg[grid.index(gutter, 1)] == bg);
        try std.testing.expect(grid.bg[grid.index(gutter + 3, 1)] != bg);
    }
}

test "View: a secondary caret stays visible over the copy flash" {
    var style: ui.style.PaintStyle = .{};
    applyFlagPaint(&style, CellFlag.secondary_cursor | CellFlag.selection_flash, null, true);
    try std.testing.expectEqual((ui.SelectionFlash.Colors{}).background, style.background.?);
    try std.testing.expect(style.underline.?);
    try std.testing.expect(!style.reverse.?);

    style = .{};
    applyFlagPaint(&style, CellFlag.secondary_cursor, null, true);
    // 0.7 * 200 + 0.3 * 30 = 149 over the fallback editor background.
    try std.testing.expectEqual(color(.{ 149, 149, 149 }), style.background.?);
    try std.testing.expectEqual(color(cursor_background_fallback), style.color.?);
    try std.testing.expect(!style.reverse.?);
}

test "View: secondary caret dims the editor cursor color" {
    const color_utils = @import("../vs/platform/theme/common/colorUtils.zig");
    const color_theme = @import("../vs/workbench/services/themes/common/colorThemeData.zig");
    var registry = color_utils.ColorRegistry.init(std.testing.allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(std.testing.allocator, &registry, "test-secondary-cursor", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editorCursor.foreground", "#aabbcc" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);

    var style: ui.style.PaintStyle = .{};
    applyFlagPaint(&style, CellFlag.secondary_cursor, &palette, true);
    // 0.7 * #aabbcc over the #101010 editor background.
    try std.testing.expectEqual(color(.{ 124, 136, 148 }), style.background.?);
    // The main cursor's glyph color is the editor background when the theme
    // does not define `editorCursor.background`.
    try std.testing.expectEqual(color(.{ 0x10, 0x10, 0x10 }), style.color.?);
    try std.testing.expect(!style.reverse.?);
}
