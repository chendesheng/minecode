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
//! hardware cursor output replace the browser edit context. As in
//! textAreaEditContext.ts, a keydown listener relays the original event to
//! ViewController. The terminal has no keypress phase to suppress on Escape.
//! Mounted text panes listen on the view root as in controller/mouseHandler.ts.
//! Composite controls still translate cells for each embedded editor.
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
const ViewBinding = @import("../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const folding_contribution = @import("../../contrib/folding/browser/folding.zig").FoldingController;
const std = @import("std");
const ui = @import("ui");
const CursorColumns = @import("../../common/core/cursorColumns.zig").CursorColumns;

const Editor = @import("../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const terminal_decorations = @import("../../browser/widget/codeEditor/terminalModelDecorations.zig");
const editor_view = @import("../../browser/widget/codeEditor/terminalEditorView.zig");
const TerminalViewHost = @import("../../browser/widget/codeEditor/terminalViewHost.zig").TerminalViewHost;
const tokenization = @import("../../common/tokenizationRegistry.zig");
const CursorState = @import("../../common/cursorCommon.zig").CursorState;
const Position = @import("../../common/core/position.zig").Position;
const Range = @import("../../common/core/range.zig").Range;
const Selection = @import("../../common/core/selection.zig").Selection;
const line_renderer = @import("../../common/viewLayout/viewLineRenderer.zig");
const editorBrowser = @import("../../browser/editorBrowser.zig");
const editor_css = @import("../../browser/editorCss.zig");
const editor_contrib_css = @import("../../contrib/editorContribCss.zig");
const decorationsOverviewRuler = @import("../../browser/viewParts/overviewRuler/decorationsOverviewRuler.zig");
const model_module = @import("../../common/model.zig");
const ModelDeltaDecoration = model_module.ModelDeltaDecoration;
const ModelDecorationOptions = model_module.ModelDecorationOptions;
const OverviewRulerLane = model_module.OverviewRulerLane;
const MarkerService = @import("../../../platform/markers/common/markerService.zig").MarkerService;
const MarkerDecorationsService = @import("../../common/services/markerDecorationsService.zig").MarkerDecorationsService;
const markers_mod = @import("../../../platform/markers/common/markers.zig");
const computeIndentLevel = @import("../../common/model/utils.zig").computeIndentLevel;
const rulers_mod = @import("../../browser/viewParts/rulers/rulers.zig");
const scroll_decoration = @import("../../browser/viewParts/scrollDecoration/scrollDecoration.zig");
const overlay_widgets_mod = @import("../../browser/viewParts/overlayWidgets/overlayWidgets.zig");
const mouse_target = @import("../../browser/controller/mouseTarget.zig");
const mouse_handler_mod = @import("../../browser/controller/mouseHandler.zig");
const TerminalMouseHandler = mouse_handler_mod.TerminalMouseHandler;
const content_widgets_mod = @import("../../browser/viewParts/contentWidgets/contentWidgets.zig");
const margin_mod = @import("../../browser/viewParts/margin/margin.zig");
const view_line_mod = @import("../../browser/viewParts/viewLines/viewLine.zig");
const ViewLine = view_line_mod.ViewLine;
const view_lines_mod = @import("../../browser/viewParts/viewLines/viewLines.zig");
const ViewLines = view_lines_mod.ViewLines;
const ViewOverlayWidgets = overlay_widgets_mod.ViewOverlayWidgets;
const ViewContentWidgets = content_widgets_mod.ViewContentWidgets;
const ContentWidgetEntry = content_widgets_mod.ContentWidgetEntry;
const view_events = @import("../../common/viewEvents.zig");
const editor_options = @import("../../common/config/editorOptions.zig");
const terminal_editor_config = @import("../../browser/config/terminalEditorConfiguration.zig");
const editor_theme = @import("../../common/editorTheme.zig");
const IColorTheme = @import("../../../platform/theme/common/themeService.zig").IColorTheme;
const theme_mod = @import("../../../platform/theme/common/theme.zig");

const gutter_color = [3]u8{ 110, 110, 110 };
const continuation_color = [3]u8{ 90, 90, 90 };
const tilde_color = [3]u8{ 70, 70, 70 };
pub const indent_guide_color = [3]u8{ 60, 62, 64 };
pub const indent_guide_active_color = [3]u8{ 96, 100, 104 };
/// Upstream `viewLines.css` paints visible whitespace with
/// `editorWhitespace.foreground`. Themes that do not define it fall back here
/// to the default foreground faded over the editor background, so whitespace
/// is one dim color everywhere instead of the surrounding token color.
const whitespace_foreground_id = "editorWhitespace.foreground";
pub const whitespace_fallback_alpha = 0.3;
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
pub const dark_bracket_highlight_colors = [_][3]u8{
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
pub const dark_unexpected_bracket_color = [3]u8{ 210, 20, 21 };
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
pub const current_line_background = [3]u8{ 32, 32, 36 };
const cursor_foreground_fallback = [3]u8{ 200, 200, 200 };
pub const cursor_background_fallback = [3]u8{ 30, 30, 30 };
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

pub const DecorationOwner = terminal_decorations.DecorationOwner;

pub const CellFlag = struct {
    pub const normal: u32 = 0;
    pub const selected: u32 = 1 << 0;
    pub const secondary_cursor: u32 = 1 << 1;
    pub const find_match: u32 = 1 << 2;
    pub const current_find_match: u32 = 1 << 3;
    pub const find_scope: u32 = 1 << 4;
    pub const bracket_match: u32 = 1 << 5;
    pub const hover_highlight: u32 = 1 << 6;
    pub const word_highlight_text: u32 = 1 << 7;
    pub const word_highlight: u32 = 1 << 8;
    pub const word_highlight_strong: u32 = 1 << 9;
    pub const snippet_placeholder: u32 = 1 << 10;
    pub const finish_snippet_placeholder: u32 = 1 << 11;
    pub const value_set_replacement: u32 = 1 << 12;
    pub const search_range_highlight: u32 = 1 << 13;
    pub const diagnostic_error: u32 = 1 << 14;
    pub const diagnostic_warning: u32 = 1 << 15;
    pub const diagnostic_info: u32 = 1 << 16;
    pub const diagnostic_hint: u32 = 1 << 17;
    /// `.squiggly-unnecessary`: the main dashed/dim hint decoration.
    pub const diagnostic_unnecessary: u32 = 1 << 18;
    /// `.squiggly-inline-deprecated`: the inline line-through tag.
    pub const diagnostic_deprecated: u32 = 1 << 19;
    pub const char_insert: u32 = 1 << 20;
    pub const char_delete: u32 = 1 << 21;
    /// `.squiggly-inline-unnecessary`: the inline opacity/dim tag.
    pub const diagnostic_inline_unnecessary: u32 = 1 << 22;
    pub const search_editor_match: u32 = 1 << 23;
    pub const inline_deleted_text: u32 = 1 << 24;
    pub const diff_deleted_selection: u32 = 1 << 25;
    pub const symbol_highlight: u32 = 1 << 26;
    pub const quickfix_highlight: u32 = 1 << 27;
    pub const selection_highlight: u32 = 1 << 29;
    pub const unicode_highlight: u32 = 1 << 31;
    pub const definition_link: u32 = 1 << 30;
    pub const selection_flash: u32 = 1 << 28;
};

pub const find_match_background = [3]u8{ 80, 70, 20 };
const current_find_match_background = [3]u8{ 200, 120, 0 };
const current_find_match_foreground = [3]u8{ 0, 0, 0 };
const find_scope_background = [3]u8{ 40, 50, 70 };
pub const bracket_match_background = [3]u8{ 45, 80, 55 };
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
pub const selection_background_dark = [3]u8{ 0x26, 0x4F, 0x78 };
pub const selection_background_light = [3]u8{ 0xAD, 0xD6, 0xFF };
pub const selection_background_hc_dark = [3]u8{ 0xF3, 0xF5, 0x18 };
pub const selection_background_hc_light = [3]u8{ 0x0F, 0x4A, 0x85 };
pub const selection_foreground_hc_dark = [3]u8{ 0x00, 0x00, 0x00 };
pub const selection_foreground_hc_light = [3]u8{ 0xFF, 0xFF, 0xFF };
pub const default_text_color = [3]u8{ 204, 204, 204 };
const selection_text_alpha: f32 = 0.7;

pub const diff_insert_line_background = [3]u8{ 55, 61, 41 };
const diff_delete_line_background = [3]u8{ 75, 24, 24 };
pub const diff_filler_background = [3]u8{ 40, 42, 44 };
pub const diff_insert_char_background = [3]u8{ 74, 84, 45 };
const diff_delete_char_background = [3]u8{ 92, 30, 30 };

pub const overview_find_color = terminal_decorations.overview_find_color;
pub const overview_bracket_color = terminal_decorations.overview_bracket_color;
pub const overview_word_color = terminal_decorations.overview_word_color;
const overview_cursor_color = [3]u8{ 92, 93, 91 };
const overview_secondary_cursor_color = [3]u8{ 86, 70, 26 };
pub const scrollbar_thumb_color = [3]u8{ 108, 108, 108 };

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
    // A local control can also send its sample into the document. Do not
    // feed that event back to the same mouse handler as it bubbles.
    local_mouse: ?*ui.MouseEvent = null,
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
    ghost_text: @import("../../contrib/inlineCompletions/browser/ghostText.zig").GhostText,
    sticky_host_storage: @import("../../contrib/stickyScroll/browser/stickyScrollHost.zig").StickyScrollHost = undefined,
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
    tab_focus: ?*@import("../../browser/config/tabFocus.zig").TabFocus = null,
    stop_rendering_listener: usize = undefined,
    tab_focus_listener: ?usize = null,
    /// Bridges the terminal editor to the ported `ViewLines` stack. The
    /// renderer below consumes its rendered line records.
    terminal_view_host: *TerminalViewHost,
    /// Active color theme; null keeps the standalone fallback colors.
    theme_colors: ?IColorTheme = null,
    /// Host services for the sticky-scroll context menu.
    sticky_menu_service: ?@import("../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService = null,
    sticky_commands: ?@import("../../common/languages.zig").CommandHost = null,
    sticky_definition_context: ?*anyopaque = null,
    sticky_definition: ?*const fn (context: *anyopaque, position: @import("../../common/core/position.zig").Position) void = null,
    sticky_has_definition: ?*const fn (context: *anyopaque, position: @import("../../common/core/position.zig").Position) bool = null,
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

        self.stop_rendering_listener = try editor.on_did_change_configuration.listen(self, onRenderLimitChanged);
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
        self.editor.on_did_change_configuration.unlisten(self.stop_rendering_listener);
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
                _ = root.removeEventListener(self.captureListener());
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
            .measure_width = CursorColumns.measureCodepoint,
        });
        errdefer self.surface.deinit();
        try editor_css.register(self.surface.document());
        try editor_contrib_css.register(self.surface.document());
        try editor_contrib_css.hover.registerTheme(self.surface.document(), editor_theme.hoverTheme(self.theme_colors));
        try editor_contrib_css.parameter_hints.registerTheme(self.surface.document(), editor_contrib_css.parameter_hints.resolveTheme(self.themeColors()));
        try editor_contrib_css.rename.registerTheme(self.surface.document(), editor_contrib_css.rename.resolveTheme(self.themeColors()));
        try editor_contrib_css.light_bulb.registerTheme(self.surface.document(), editor_contrib_css.light_bulb.resolveTheme(self.themeColors()));
        try editor_contrib_css.message.registerTheme(self.surface.document(), editor_contrib_css.message.resolveTheme(self.themeColors()));
        self.owns_surface = true;
    }

    /// Attaches the editor element to a workbench editor instance. Moving the
    /// tab reparents the same element in the shared document.
    pub fn mountInto(self: *View, parent: *ui.Node, x: usize, y: usize, left: usize) !void {
        const surface = parent.ownerDocument().defaultView() orelse return error.MissingWindow;
        if (self.mount) |previous| {
            std.debug.assert(previous.surface == surface);
            if (self.root_node) |root| {
                if (root.parent != parent) _ = try parent.appendChild(root);
                if (previous.left != left) {
                    var style = root.style();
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
            _ = root.removeEventListener(self.captureListener());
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

    pub fn surfaceContext(self: *View) @import("../../browser/widget/codeEditor/terminalEditorView.zig").SurfaceContext {
        return .{ .surface = self.renderSurface(), .x = if (self.mount) |mounted| mounted.x else 0, .y = if (self.mount) |mounted| mounted.y else 0 };
    }

    pub fn isMounted(self: *const View) bool {
        return self.mount != null;
    }

    pub fn focusedElement(self: *View) ?*ui.Node {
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
        if (box.kind() == .element and box.styleConst().display == .none) return null;
        if (box.isText()) return if (rectHasPoint(box.rect, x, y)) box.owner else null;
        const inside = rectHasPoint(box.rect, x, y);
        var child = box.lastChild();
        while (child) |current| : (child = current.previousSibling()) {
            if (rectHasPoint(current.rect, x, y)) {
                if (zoneBoxAt(current, x, y, true)) |hit| return hit;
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
        const previous = self.local_mouse;
        self.local_mouse = event;
        defer self.local_mouse = previous;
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

    pub fn viewZones(self: *View) *@import("../../browser/viewParts/viewZones/viewZones.zig").ViewZones {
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

    /// Disabling the standalone status row gives the last row back to editor text.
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

    pub fn replaceModelDecorations(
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

    fn selectionClipboard(accessor: @import("../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) ?ui.text_selection.Clipboard {
        const clipboard = accessor.get(@import("../../../platform/clipboard/common/clipboardService.zig").clipboard_service_id) catch return null;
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
        if (event.in_default_action) return false;
        self.ensureRendered() catch return false;
        const target = self.focusedElement() orelse {
            // A standalone control may receive input before gaining DOM focus.
            event.prepareForDispatch(null, null);
            self.emitKeyDown(event);
            return event.default_prevented or event.propagation_stopped;
        };
        // Explicit editor commands already have an editing default. Only
        // deliver their listeners here, without reentering the native action.
        if (target == self.root_node) {
            _ = ui.event.dispatchSyntheticKey(target, event);
        } else {
            self.renderSurface().document().dispatchEvent(event);
        }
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
            if (event.in_default_action) return ui.event.moveFocusWithin(doc, root, direction);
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
        const widget = mouse_target.widgetFromEvent(self, event);
        if (widget == null) try self.ensureRendered();
        if (event.kind != .wheel) {
            const horizontal_hovered = self.isHorizontalScrollbarHit(event.x, event.y);
            const scrollbar = self.terminal_view_host.viewRef().scrollbarPart();
            if (scrollbar.setHorizontalHovered(horizontal_hovered)) self.invalidate();
            if (scrollbar.setHovered(!horizontal_hovered and mouseIsScrollbarHit(self, event.x, event.y))) self.invalidate();
        }
        const mouse_target_data = widget orelse try self.mouseTargetAt(event.x, event.y);
        if (self.editor.on_did_mouse_event.hasListeners()) {
            try self.editor.on_did_mouse_event.fire(.{ .target = mouse_target_data, .event = event });
            if (event.default_prevented or event.propagation_stopped) return true;
        }
        if (event.kind == .down and event.current_target != null) {
            if (event.target) |target| if (ui.Window.activationControl(target) != null) {
                self.mouse_handler.reset();
                return false;
            };
        }
        const glyph_line = if (widget == null and event.y >= self.top_inset_rows and event.x < self.editor.gutterGlyphWidth()) self.editor.viewLineAtViewportRow(event.y - self.top_inset_rows) else null;
        if (widget == null and try self.terminal_view_host.dispatchGlyphMarginMouse(glyph_line, event.x, event)) return true;
        const surface = self.renderSurface();
        const hit = if (event.kind == .move) hit: {
            const mount_x = if (self.mount) |mount| mount.x else 0;
            const mount_y = if (self.mount) |mount| mount.y else 0;
            const node = try surface.motionTargetAt(event.x + mount_x, event.y + mount_y) orelse break :hit null;
            if (self.ownsNode(node) and !self.nodeWithin(node, self.chrome_root)) {
                if (self.zoneAt(event.x + mount_x, event.y + mount_y)) |zone_node| break :hit zone_node;
            }
            break :hit if (self.ownsNode(node)) node else null;
        } else try self.elementAt(event.x, event.y);
        const target = hit orelse (self.root_node orelse return false);
        // A mounted editor can receive the bubbling DOM event directly.
        // Keep mouse target and selection processing, without dispatching
        // that same sample recursively into its containing control.
        if (event.current_target == null or event.document != surface.document()) self.dispatchAt(target, event);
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
            .focus_text_area = mouseFocusTextArea,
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

    fn mouseFocusTextArea(context: *anyopaque) void {
        const self: *View = @ptrCast(@alignCast(context));
        self.focusEditor();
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

    fn mouseDispatchNavigation(context: *anyopaque, data: @import("../../browser/view/viewController.zig").IMouseDispatchData) void {
        const self: *View = @ptrCast(@alignCast(context));
        const view_controller = @import("../../browser/view/viewController.zig");
        var commands = @import("../../browser/coreCommands.zig").NavigationCommands{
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
        return @import("../../../base/common/timeCompat.zig").milliTimestamp(self.editor.clockIo());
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

    fn mouseWhitespaceAtRow(context: *anyopaque, row: usize) !?@import("../../common/viewModel.zig").IViewWhitespaceViewportData {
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

    fn mouseInjectedTextAtViewPoint(context: *anyopaque, view_line: usize, column: usize) !?@import("../../common/modelLineProjectionData.zig").InjectedText {
        const self: *View = @ptrCast(@alignCast(context));
        return self.editor.injectedTextAtViewPoint(view_line, column);
    }

    fn mouseGlyphLaneAt(context: *anyopaque, line: usize, column: usize) ?@import("../../common/model.zig").GlyphMarginLane {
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
            var style = root.style();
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
    pub fn themeColors(self: *View) ?IColorTheme {
        return self.theme_colors;
    }

    pub fn setThemeColors(self: *View, theme: ?IColorTheme) void {
        self.setTheme(theme);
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

    fn setTheme(self: *View, theme: ?IColorTheme) void {
        self.theme_colors = theme;
        self.editor.on_did_change_color_theme.fire(self.themeColors()) catch {};
        _ = self.terminal_view_host.setColorTheme(if (theme) |t| t.theme_type else .DARK);
        if (self.owns_surface) {
            editor_contrib_css.hover.registerTheme(self.surface.document(), editor_theme.hoverTheme(theme)) catch {};
            editor_contrib_css.parameter_hints.registerTheme(self.surface.document(), editor_contrib_css.parameter_hints.resolveTheme(theme)) catch {};
            editor_contrib_css.rename.registerTheme(self.surface.document(), editor_contrib_css.rename.resolveTheme(theme)) catch {};
            editor_contrib_css.light_bulb.registerTheme(self.surface.document(), editor_contrib_css.light_bulb.resolveTheme(theme)) catch {};
            editor_contrib_css.message.registerTheme(self.surface.document(), editor_contrib_css.message.resolveTheme(theme)) catch {};
        }
        self.ghost_text.editor_foreground = editor_theme.resolveColor(theme, "editor.foreground", .{ 212, 212, 212 });
        self.ghost_text.foreground = editor_theme.resolveColor(theme, "editorGhostText.foreground", .{ 128, 128, 128 });
        self.ghost_text.background = if (theme) |t| editor_theme.optionalColor(t, "editorGhostText.background") else null;
        self.ghost_text.removed_background = if (theme) |t| editor_theme.optionalColor(t, "inlineEdit.modifiedChangedTextBackground") else null;
        self.terminal_view_host.viewRef().marginPart().setTheme(marginTheme(theme));
        self.terminal_view_host.setWordWrapIndicatorColor(themedColor(theme, "editorWordWrapIndicator.foreground", .{ 150, 150, 150 }));
        self.terminal_view_host.viewRef().scrollbarPart().setTheme(.{
            .track = themedColor(theme, "editor.background", .{ 30, 30, 30 }),
            .thumb = themedColor(theme, "scrollbarSlider.background", .{ 108, 108, 108 }),
            .thumb_hover = themedColor(theme, "scrollbarSlider.hoverBackground", .{ 160, 160, 160 }),
            .thumb_active = themedColor(theme, "scrollbarSlider.activeBackground", .{ 200, 200, 200 }),
        });
        self.terminal_view_host.viewRef().scrollbarPart().overview.setCursorColors(
            overviewCursorColor(theme, "editorCursor.foreground", .{ 200, 200, 200 }),
            overviewCursorColor(theme, "editorMultiCursor.secondary.foreground", .{ 86, 70, 26 }),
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
            if (self.theme_colors) |theme| {
                if (theme.getRawColor(id)) |raw| {
                    if (raw.a > 0.001) resolved = editor_theme.compositeOver(raw, editor_theme.resolveBackground(self.theme_colors));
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
        self.unexpected_bracket_color = editor_theme.resolveColor(self.theme_colors, "editorBracketHighlight.unexpectedBracket.foreground", fallback.unexpected);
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
        return editor_theme.resolveOpaqueColor(self.theme_colors, id);
    }

    fn fadedColor(self: *const View, value: ui.Color, alpha: f32) ui.Color {
        return fadeOver(value, alpha, editor_theme.resolveBackground(self.theme_colors));
    }

    fn whitespaceColor(self: *const View) ui.Color {
        if (self.resolveThemeColor(whitespace_foreground_id)) |value| return value;
        const foreground = editor_theme.resolveForeground(self.theme_colors);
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
    pub fn bindTabFocus(self: *View, mode: *@import("../../browser/config/tabFocus.zig").TabFocus) !void {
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
    fn onRenderLimitChanged(ev: editor_options.ConfigurationChangedEvent, self: *View) !void {
        if (!ev.hasChanged(.stopRenderingLineAfter)) return;
        const limit = self.editor.contribution_options.stop_rendering_line_after;
        if (self.terminal_view_host.options.get(.stopRenderingLineAfter) == limit) return;
        self.terminal_view_host.options.set(.stopRenderingLineAfter, limit);
        var changes: terminal_editor_config.ChangeSet = @splat(false);
        changes[@backingInt(editor_options.EditorOption.stopRenderingLineAfter)] = true;
        const source = editor_options.ConfigurationChangedEvent.init(&changes);
        self.editor.emitViewEvent(.{ .ViewConfigurationChanged = view_events.ViewConfigurationChangedEvent.init(source) });
        for (self.configuration_listeners.items) |listener| listener.notify(listener.context, source);
        self.invalidate();
    }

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
            .line, .all => if (self.theme_colors != null)
                if (focused)
                    editor_theme.resolveColor(self.theme_colors, "editor.lineHighlightBackground", current_line_background)
                else
                    editor_theme.resolveColor(self.theme_colors, "editor.inactiveLineHighlightBackground", current_line_background)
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

    pub fn visibleRowOf(self: *View, position: Position) ?usize {
        const view_position = self.editor.viewPositionOfModelPosition(position);
        return self.editor.visibleRowOfViewLine(view_position.lineNumber);
    }

    /// Gives the keyboard back to the editor after a content widget closes.
    pub fn attachStickyMenuServices(
        self: *View,
        service: @import("../../../platform/contextview/browser/contextMenuService.zig").IContextMenuService,
        commands: @import("../../common/languages.zig").CommandHost,
    ) void {
        self.sticky_menu_service = service;
        self.sticky_commands = commands;
    }

    pub fn attachStickyDefinition(
        self: *View,
        context: *anyopaque,
        go: *const fn (context: *anyopaque, position: @import("../../common/core/position.zig").Position) void,
        has: ?*const fn (context: *anyopaque, position: @import("../../common/core/position.zig").Position) bool,
    ) void {
        self.sticky_definition_context = context;
        self.sticky_definition = go;
        self.sticky_has_definition = has;
    }

    fn showStickyContextMenu(self: *View, x: usize, y: usize) !void {
        const service = self.sticky_menu_service orelse return;
        const Menu = @import("../../../platform/contextview/browser/contextMenuHandler.zig").Menu;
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
        root.setFocusable(true);
        try root.addEventListener(self.captureListener());
        try root.addEventListener(.{
            .context = self,
            .mouse_down = onMouse,
            .mouse_up = onMouse,
            .mouse_move = onMouse,
            .wheel = onWheel,
            .mouse_leave = onMouseLeave,
            .focus = onEditorFocus,
            .blur = onEditorBlur,
        });
        if (self.mount) |mount| {
            _ = try mount.parent.appendChild(root);
            _ = root.retain();
        } else doc.setRoot(root);
        self.root_node = root;
        return root;
    }

    // A terminal supplies press/release, but no independent browser click.
    // Record widget presses before their target can stop propagation.
    // Selection and other editor defaults still run only on bubble.
    fn onWidgetPress(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *View = @ptrCast(@alignCast(context.?));
        if (event.button != .left or event == self.local_mouse) return;
        const mount = self.mount orelse return;
        const view = ViewBinding.currentView(self.editor) orelse return;
        if (!view.dom_mouse or view.context != @as(*anyopaque, @ptrCast(self))) return;
        if (mouse_target.widgetFromEvent(self, event) == null) return;
        self.mouse_handler.reset();
        if (ui.Window.activationControl(event.target orelse return) != null) return;
        self.mouse_handler.press = .{ .x = event.x -| mount.x, .y = event.y -| mount.y };
    }

    // MouseHandler listens on the editor view node. Terminal cells are
    // relative to the mount, while DOM listeners retain window coordinates.
    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *View = @ptrCast(@alignCast(context.?));
        const mount = self.mount orelse return;
        if (event == self.local_mouse or event.default_prevented) return;
        const view = ViewBinding.currentView(self.editor) orelse return;
        if (!view.dom_mouse or view.context != @as(*anyopaque, @ptrCast(self))) return;
        var local = event.*;
        local.x -|= mount.x;
        local.y -|= mount.y;
        _ = @import("../../browser/widget/codeEditor/codeEditorWidgetTerminalInput.zig").handleViewMouse(self.editor, view, &local) catch |err| {
            self.editor.setMessage("mouse failed: {s}", .{@errorName(err)});
            return;
        };
        if (local.default_prevented) event.preventDefault();
        if (local.immediate_stopped) event.stopImmediatePropagation() else if (local.propagation_stopped) event.stopPropagation();
    }

    const InputCommands = @import("../../browser/coreCommands.zig").NavigationCommands;
    const InputController = @import("../../browser/view/viewController.zig").ViewController;

    fn inputController(self: *View, commands: *InputCommands) InputController {
        commands.* = .{ .editor = self.editor, .reveal_type = .none };
        var controller = InputController.init(self.terminal_view_host.context.configuration, self.terminal_view_host.viewModelInterface(), self.editor.model, commands.interface());
        self.editor.bindViewUserInputEvents(&controller.user_input_events);
        return controller;
    }

    // The terminal has no TextAreaEditContext. Relay its decoded keydown
    // through the same view and widget events before running DOM defaults.
    fn captureListener(self: *View) ui.Listener {
        return .{ .context = self, .capture = true, .mouse_down = onWidgetPress, .key_down = onKeyDown };
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *View = @ptrCast(@alignCast(context.?));
        if (!event.default_prevented) self.emitKeyDown(event);
    }

    fn emitKeyDown(self: *View, event: *ui.KeyEvent) void {
        var commands: InputCommands = undefined;
        var controller = self.inputController(&commands);
        controller.emitKeyDown(event);
    }

    fn onMouseLeave(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *View = @ptrCast(@alignCast(context.?));
        // MouseHandler._onMouseLeave emits a partial event without a text
        // target. Convert the window cell to the mounted editor's space.
        var local = event.*;
        if (self.mount) |mount| {
            local.x -|= mount.x;
            local.y -|= mount.y;
        }
        var commands: InputCommands = undefined;
        var controller = self.inputController(&commands);
        controller.emitMouseLeave(.{ .event = &local });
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

    /// Port of `View.refreshFocusState`: after a visibility transition,
    /// reconcile text focus with the actual terminal focus. A hidden editor
    /// is not focusable, mirroring DOM `hasFocus()` after `display: none`.
    pub fn refreshFocusState(self: *View) void {
        if (self.mount == null and !self.owns_surface) return;
        const focused = self.editor.visible and self.focusedElement() != null;
        self.textFocusChanged(focused);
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
            themedColor(self.theme_colors, @import("../../browser/widget/diffEditor/registrations.contribution.zig").diffMoveBorderActive, .{ 255, 165, 0 })
        else
            themedColor(self.theme_colors, @import("../../browser/widget/diffEditor/registrations.contribution.zig").diffMoveBorder, .{ 139, 139, 139 });
        return .{ .border_color = border };
    }

    /// Renders the standalone editor surface to an ANSI writer.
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

    pub fn stickyScrollHost(self: *View) @import("../../contrib/stickyScroll/browser/stickyScrollHost.zig").StickyScrollHost {
        const Host = @import("../../contrib/stickyScroll/browser/stickyScrollHost.zig").StickyScrollHost;
        const Colors = @import("../../contrib/stickyScroll/browser/stickyScrollWidget.zig").Colors;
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
            fn goToDefinition(context: *anyopaque, position: @import("../../common/core/position.zig").Position) void {
                const view = get(context);
                if (view.sticky_definition) |go| {
                    if (view.sticky_definition_context) |target| go(target, position);
                }
            }
            fn hasDefinition(context: *anyopaque, position: @import("../../common/core/position.zig").Position) bool {
                const view = get(context);
                const has = view.sticky_has_definition orelse return false;
                return if (view.sticky_definition_context) |target| has(target, position) else false;
            }
            fn colors(context: *anyopaque) Colors {
                const fallback_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
                const fallback_hover = ui.Color{ .r = 42, .g = 45, .b = 46 };
                const fallback_line_number = ui.Color{ .r = 110, .g = 110, .b = 110 };
                const view = get(context);
                if (view.theme_colors) |theme| {
                    const background = editor_theme.resolveBackground(theme);
                    return .{
                        .background = editor_theme.resolveColorOr(theme, "editorStickyScroll.background", background),
                        .fold_collapsed = editor_theme.treeTwistie(theme, false),
                        .fold_expanded = editor_theme.treeTwistie(theme, true),
                        .gutter_background = editor_theme.resolveColorOr(theme, "editorStickyScrollGutter.background", background),
                        .hover_background = editor_theme.resolveColorOr(theme, "editorStickyScrollHover.background", fallback_hover),
                        .line_number = editor_theme.resolveColor(theme, "editorLineNumber.foreground", .{
                            fallback_line_number.r,
                            fallback_line_number.g,
                            fallback_line_number.b,
                        }),
                        .border = editor_theme.resolveColorOr(theme, "editorStickyScroll.border", editor_theme.resolveColor(theme, "focusBorder", .{ 0x00, 0x7f, 0xd4 })),
                        .shadow = editor_theme.resolveColorOr(theme, "editorStickyScroll.shadow", editor_theme.resolveColor(theme, "widget.shadow", .{ 0, 0, 0 })),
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
            @import("../../contrib/linkedEditing/browser/linkedEditing_css.zig").applyPaint(&value, classes, self.theme_colors, editor_theme.resolveBackground(self.theme_colors));
            @import("../../contrib/colorPicker/browser/colorDetector.zig").applyPaint(&value, classes, editor_theme.resolveBackground(self.theme_colors));
            @import("../../contrib/inlayHints/browser/inlayHintsContribution.zig").applyPaint(&value, classes, @import("../../contrib/inlayHints/browser/inlayHintsContribution.zig").resolveTheme(self.themeColors()));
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
            const matching = @import("../../contrib/bracketMatching/browser/bracketMatching.zig");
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
                .background = if (self.theme_colors != null) editor_theme.resolveBackground(self.theme_colors) else null,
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
            .current_line_border = if (self.renderSurface().cellBorders() and self.theme_colors != null and self.theme_colors.?.defines("editor.lineHighlightBorder"))
                editor_theme.resolveColor(self.theme_colors, "editor.lineHighlightBorder", .{ 0, 122, 204 })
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
    pub fn appendOverviewMarkers(
        self: *View,
        markers: *std.array_list.Managed(decorationsOverviewRuler.Decoration),
    ) !void {
        const model = self.terminal_view_host.context.view_model;
        const ranges = try model.get_all_overview_ruler_decorations.?(model.context, self.allocator);
        defer self.allocator.free(ranges);
        for (ranges) |range| {
            var marker = range;
            if (range.theme_id) |id| {
                if (self.theme_colors != null) {
                    const resolved = editor_theme.resolveColor(self.theme_colors, id, marker.color);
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

fn bracketFallbackPalette(theme: ?IColorTheme) BracketFallbackPalette {
    const theme_type = if (theme) |t| t.theme_type else .DARK;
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
            style.color = if (view.theme_colors != null) editor_theme.resolveBackground(view.theme_colors) else .{ .r = 30, .g = 30, .b = 30 };
            style.background = null;
            return;
        }
        if (std.mem.eql(u8, class_name, "inline-completion-text-to-replace")) {
            style.underline = true;
            return;
        }
        if (std.mem.eql(u8, class_name, "selection-anchor")) {
            style.background = editor_theme.resolveColor(view.theme_colors, "selectionAnchor.background", .{ 0, 122, 204 });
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

fn marginTheme(theme: ?IColorTheme) margin_mod.Theme {
    const line_number = themedColor(theme, "editorLineNumber.foreground", .{ 110, 110, 110 });
    const background = if (theme != null) editor_theme.resolveBackground(theme) else color(.{ 30, 30, 30 });
    const dimmed_fallback = [3]u8{
        @intFromFloat(@round(@as(f32, @floatFromInt(line_number.r)) * 0.4 + @as(f32, @floatFromInt(background.r)) * 0.6)),
        @intFromFloat(@round(@as(f32, @floatFromInt(line_number.g)) * 0.4 + @as(f32, @floatFromInt(background.g)) * 0.6)),
        @intFromFloat(@round(@as(f32, @floatFromInt(line_number.b)) * 0.4 + @as(f32, @floatFromInt(background.b)) * 0.6)),
    };
    return .{
        .icons = if (theme) |t| t.iconPresenter() else null,
        .line_number = line_number,
        .line_number_active = themedColor(theme, "editorLineNumber.activeForeground", .{ 204, 204, 204 }),
        .line_number_dimmed = themedColor(theme, "editorLineNumber.dimmedForeground", dimmed_fallback),
        .gutter_background = editor_theme.resolveColorOr(theme, "editorGutter.background", background),
        .continuation = themedColor(theme, "editorLineNumber.foreground", .{ 90, 90, 90 }),
        .filler = themedColor(theme, "editorLineNumber.foreground", .{ 70, 70, 70 }),
        .folding_control = themedColor(theme, "editorGutter.foldingControlForeground", .{ 110, 110, 110 }),
        .current_line_background = themedColor(theme, "editor.lineHighlightBackground", .{ 40, 40, 40 }),
        .diff_inserted_background = if (theme) |t| editor_theme.optionalColor(t, "diffEditorGutter.insertedLineBackground") else null,
        .added_primary = themedColor(theme, "editorGutter.addedBackground", .{ 72, 126, 2 }),
        .modified_primary = themedColor(theme, "editorGutter.modifiedBackground", .{ 137, 85, 3 }),
        .diff_removed_background = if (theme) |t| editor_theme.optionalColor(t, "diffEditorGutter.removedLineBackground") else null,
        .deleted_primary = themedColor(theme, "editorGutter.deletedBackground", .{ 173, 7, 7 }),
        .added_secondary = themedColor(theme, "editorGutter.addedBackground", .{ 47, 75, 6 }),
        .modified_secondary = themedColor(theme, "editorGutter.modifiedBackground", .{ 84, 54, 6 }),
        .deleted_secondary = themedColor(theme, "editorGutter.deletedBackground", .{ 98, 11, 11 }),
    };
}

fn themedColor(theme: ?IColorTheme, id: []const u8, fallback: [3]u8) ui.Color {
    return editor_theme.resolveColor(theme, id, fallback);
}

fn overviewCursorColor(theme: ?IColorTheme, id: []const u8, fallback: [3]u8) [3]u8 {
    if (theme == null) return fallback;
    const cursor = editor_theme.resolveColor(theme, id, fallback);
    const background = editor_theme.resolveBackground(theme);
    const alpha = 0.7;
    return [3]u8{
        @intFromFloat(@round(@as(f32, @floatFromInt(cursor.r)) * alpha + @as(f32, @floatFromInt(background.r)) * (1 - alpha))),
        @intFromFloat(@round(@as(f32, @floatFromInt(cursor.g)) * alpha + @as(f32, @floatFromInt(background.g)) * (1 - alpha))),
        @intFromFloat(@round(@as(f32, @floatFromInt(cursor.b)) * alpha + @as(f32, @floatFromInt(background.b)) * (1 - alpha))),
    };
}

pub const SelectionFallback = struct {
    background: [3]u8,
    foreground: ?[3]u8 = null,
};

pub fn selectionFallback(theme_type: theme_mod.ColorScheme) SelectionFallback {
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

fn applySelectionPaint(style: *ui.style.PaintStyle, theme: ?IColorTheme, focused: bool) void {
    const theme_type = if (theme) |t| t.theme_type else .DARK;
    const fallback = selectionFallback(theme_type);
    const active_background = themedColor(theme, "editor.selectionBackground", fallback.background);
    const background = if (focused)
        active_background
    else if (theme != null)
        editor_theme.resolveColorOr(theme, "editor.inactiveSelectionBackground", active_background)
    else
        active_background;
    style.background = background;

    if (fallback.foreground) |foreground| {
        style.color = themedColor(theme, "editor.selectionForeground", foreground);
        return;
    }
    const text = style.color orelse editor_theme.resolveForeground(theme);
    style.color = fadeOver(text, selection_text_alpha, background);
}

fn setDecorationBackground(
    style: *ui.style.PaintStyle,
    theme: ?IColorTheme,
    id: []const u8,
    fallback: [3]u8,
    selection_under: bool,
) bool {
    const t = theme orelse {
        if (selection_under) return false;
        style.background = color(fallback);
        return true;
    };
    const base_bg = style.background orelse editor_theme.resolveBackground(theme);
    if (selection_under) {
        const raw = t.getRawColor(id) orelse return false;
        if (raw.a >= 0.999) return false;
        style.background = editor_theme.compositeOver(raw, base_bg);
        return true;
    }
    style.background = editor_theme.resolveColorOver(theme, id, fallback, base_bg);
    return true;
}

pub fn applyFlagPaint(style: *ui.style.PaintStyle, flag: u32, palette: ?IColorTheme, focused: bool) void {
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
    if (flag & CellFlag.unicode_highlight != 0) {
        const unicode_css = @import("../../contrib/unicodeHighlighter/browser/unicodeHighlighter_css.zig");
        unicode_css.applyBorder(style);
        _ = setDecorationBackground(style, palette, unicode_css.background, unicode_css.fallback, selection_under);
    }
    if (flag & CellFlag.definition_link != 0) style.underline = true;
    if (flag & CellFlag.selection_highlight != 0) {
        _ = setDecorationBackground(style, palette, "editor.selectionHighlightBackground", word_highlight_background, selection_under);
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
            if (palette) |theme| if (theme.defines("editor.findMatchBorder")) {
                style.color = editor_theme.resolveColor(theme, "editor.findMatchBorder", current_find_match_foreground);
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
        const colors = editor_theme.flashColors(palette);
        style.background = colors.background;
        style.color = colors.foreground;
        if (flag & CellFlag.secondary_cursor != 0) {
            style.underline = true;
            style.reverse = false;
        }
    } else if (flag & CellFlag.secondary_cursor != 0) {
        const editor_background = if (palette != null) editor_theme.resolveBackground(palette) else color(cursor_background_fallback);
        const cursor = if (palette != null)
            editor_theme.resolveColorOr(palette, "editorMultiCursor.secondary.foreground", editor_theme.resolveColor(palette, "editorCursor.foreground", cursor_foreground_fallback))
        else
            color(cursor_foreground_fallback);
        style.background = fadeOver(cursor, secondary_cursor_dim_alpha, editor_background);
        style.color = if (palette != null)
            editor_theme.resolveColorOr(palette, "editorMultiCursor.secondary.background", editor_theme.resolveColorOr(palette, "editorCursor.background", editor_background))
        else
            color(cursor_background_fallback);
        style.reverse = false;
    }
}

/// Whether a rendered line's cell column is occupied by a non-whitespace glyph.
/// Uses the cell-width mapping instead of indexing UTF-8 bytes (R10).
fn renderedCellOccupied(rendered: *const @import("../../common/viewLayout/viewLineRenderer.zig").RenderedLine, cell: usize) bool {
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
fn lineBackground(decorations: []const @import("../../browser/viewParts/decorations/decorations.zig").LineDecoration, palette: ?IColorTheme) ?ui.Color {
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
                const base = if (palette != null) editor_theme.resolveBackground(palette) else color(.{ 30, 30, 30 });
                const fallback: [3]u8 = .{
                    @intFromFloat(@round(@as(f32, @floatFromInt(base.r)) * 0.84 + 116.0 * 0.16)),
                    @intFromFloat(@round(@as(f32, @floatFromInt(base.g)) * 0.84 + 116.0 * 0.16)),
                    @intFromFloat(@round(@as(f32, @floatFromInt(base.b)) * 0.84 + 116.0 * 0.16)),
                };
                result = themedColor(palette, "diffEditor.unchangedCodeBackground", fallback);
            } else if (std.mem.eql(u8, class_name, "folded-background")) {
                const selection = themedColor(palette, "editor.selectionBackground", selection_background_dark);
                const background = if (palette != null) editor_theme.resolveBackground(palette) else color(.{ 30, 30, 30 });
                result = .{
                    .r = @intFromFloat(@round(@as(f32, @floatFromInt(selection.r)) * 0.3 + @as(f32, @floatFromInt(background.r)) * 0.7)),
                    .g = @intFromFloat(@round(@as(f32, @floatFromInt(selection.g)) * 0.3 + @as(f32, @floatFromInt(background.g)) * 0.7)),
                    .b = @intFromFloat(@round(@as(f32, @floatFromInt(selection.b)) * 0.3 + @as(f32, @floatFromInt(background.b)) * 0.7)),
                };
                if (palette != null) result = editor_theme.resolveColorOr(palette, "editor.foldBackground", result.?);
            }
        }
    }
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

pub fn decorationBit(class_name: []const u8) ?u32 {
    if (std.mem.eql(u8, class_name, "findMatch") or std.mem.eql(u8, class_name, "findMatchInline")) return CellFlag.find_match;
    if (std.mem.eql(u8, class_name, "currentFindMatch") or std.mem.eql(u8, class_name, "currentFindMatchInline")) return CellFlag.current_find_match;
    if (std.mem.eql(u8, class_name, "findScope")) return CellFlag.find_scope;
    if (std.mem.eql(u8, class_name, "searchEditorFindMatch")) return CellFlag.search_editor_match;
    if (std.mem.eql(u8, class_name, "bracket-match") or std.mem.eql(u8, class_name, "bracket-match-inline")) return CellFlag.bracket_match;
    if (std.mem.eql(u8, class_name, "hoverHighlight")) return CellFlag.hover_highlight;
    if (std.mem.eql(u8, class_name, @import("../../contrib/unicodeHighlighter/browser/unicodeHighlighter_css.zig").class_name)) return CellFlag.unicode_highlight;
    if (std.mem.eql(u8, class_name, "goto-definition-link")) return CellFlag.definition_link;
    if (std.mem.eql(u8, class_name, "selectionHighlight")) return CellFlag.selection_highlight;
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

pub fn color(rgb: [3]u8) ui.Color {
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2] };
}

fn rgbOf(value: ui.Color) [3]u8 {
    return .{ value.r, value.g, value.b };
}

/// Terminal cells have no alpha, so upstream's `Color.transparent(0.3)`
/// guide color is composited over the editor background here.
pub fn fadeOver(value: ui.Color, alpha: f32, background: ui.Color) ui.Color {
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
