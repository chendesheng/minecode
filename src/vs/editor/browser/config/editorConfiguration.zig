// Port of `src/vs/editor/browser/config/editorConfiguration.ts` (the
// `ComputedEditorOptions` half).
//
// Terminal adaptation: upstream stores the computed values in a `unknown[]`
// indexed by `EditorOption` and reads them through a generic `get`. Zig cannot
// express a type-indexed heterogeneous array, so the values live in named
// fields and `get`/`set` map the option id to its field at comptime. The
// `IComputedEditorOptions` view of the object keeps the upstream access shape
// for common code (the layout computer, the view stack).
const std = @import("std");
const builtin = @import("builtin");

const editorOptions = @import("../../common/config/editorOptions.zig");
const fontInfo = @import("../../common/config/fontInfo.zig");
const standaloneEnums = @import("../../common/standalone/standaloneEnums.zig");

const EditorOption = editorOptions.EditorOption;
const IComputedEditorOptions = editorOptions.IComputedEditorOptions;
const OptionValueType = editorOptions.OptionValueType;
const EditorLayoutInfo = editorOptions.EditorLayoutInfo;
const EditorLayoutInfoComputer = editorOptions.EditorLayoutInfoComputer;
const EditorLayoutInfoComputerEnv = editorOptions.EditorLayoutInfoComputerEnv;
const EditorWrappingInfo = editorOptions.EditorWrappingInfo;
const EditorMinimapOptions = editorOptions.EditorMinimapOptions;
const InternalEditorScrollbarOptions = editorOptions.InternalEditorScrollbarOptions;
const InternalEditorRenderLineNumbersOptions = editorOptions.InternalEditorRenderLineNumbersOptions;
const InternalEditorPaddingOptions = editorOptions.InternalEditorPaddingOptions;
const InternalGuidesOptions = editorOptions.InternalGuidesOptions;
const EditorStickyScrollOptions = editorOptions.EditorStickyScrollOptions;
const WordWrap = editorOptions.WordWrap;
const WordWrapOverride = editorOptions.WordWrapOverride;
const RenderLineHighlight = editorOptions.RenderLineHighlight;
const RenderWhitespace = editorOptions.RenderWhitespace;
const ShowFoldingControls = editorOptions.ShowFoldingControls;
const CursorSmoothCaretAnimation = editorOptions.CursorSmoothCaretAnimation;
const CursorSurroundingLinesStyle = editorOptions.CursorSurroundingLinesStyle;
const RenderFinalNewline = editorOptions.RenderFinalNewline;
const RenderValidationDecorations = editorOptions.RenderValidationDecorations;
const ExperimentalWhitespaceRendering = editorOptions.ExperimentalWhitespaceRendering;
const GpuAcceleration = editorOptions.GpuAcceleration;
const FullwidthCharacterWidth = editorOptions.FullwidthCharacterWidth;
const MultiCursorModifier = editorOptions.MultiCursorModifier;
const WrappingIndent = editorOptions.WrappingIndent;
const AccessibilitySupport = standaloneEnums.AccessibilitySupport;
const TextEditorCursorBlinkingStyle = standaloneEnums.TextEditorCursorBlinkingStyle;
const TextEditorCursorStyle = standaloneEnums.TextEditorCursorStyle;

/// The options that `readField` can expose through `IComputedEditorOptions`.
/// Keep in sync with `optionField` above and `OptionValueType` in
/// `editorOptions.zig`.
const supported_options = [_]EditorOption{
    .allowOverflow,
    .columnSelection,
    .codeLens,
    .dragAndDrop,
    .linkedEditing,
    .renameOnType,
    .colorDecorators,
    .colorDecoratorsLimit,
    .unusualLineTerminators,
    .defaultColorDecorators,
    .colorDecoratorsActivatedOn,
    .formatOnPaste,
    .autoIndent,
    .autoIndentOnPaste,
    .autoIndentOnPasteWithinString,
    .definitionLinkOpensInPeek,
    .contextmenu,
    .selectionHighlight,
    .selectionHighlightMultiline,
    .selectionHighlightMaxLength,
    .selectedTextMatchMode,
    .formatOnType,
    .occurrencesHighlightFromAllProviders,
    .disableLayerHinting,
    .disableMonospaceOptimizations,
    .doubleClickSelectsBlock,
    .fixedOverflowWidgets,
    .glyphMargin,
    .hideCursorInOverviewRuler,
    .inertialScroll,
    .overviewRulerBorder,
    .readOnly,
    .renderControlCharacters,
    .renderLineHighlightOnlyWhenFocus,
    .renderValidationDecorations,
    .roundedSelection,
    .scrollBeyondLastLine,
    .scrollOnMiddleClick,
    .scrollPredominantAxis,
    .selectionClipboard,
    .selectOnLineNumbers,
    .tabFocusMode,
    .wordWrapIndicator,
    .folding,
    .foldingStrategy,
    .foldingHighlight,
    .foldingImportsByDefault,
    .foldingMaximumRegions,
    .parameterHints,
    .inlayHints,
    .effectiveEditContext,
    .effectiveAllowVariableFonts,
    .allowVariableLineHeights,
    .allowVariableFonts,
    .allowVariableFontsInAccessibilityMode,
    .cursorHeight,
    .cursorSurroundingLines,
    .cursorWidth,
    .lineNumbersMinChars,
    .occurrencesHighlightDelay,
    .overviewRulerLanes,
    .revealHorizontalRightPadding,
    .scrollBeyondLastColumn,
    .stopRenderingLineAfter,
    .wordWrapColumn,
    .fastScrollSensitivity,
    .fontSize,
    .lineDecorationsWidth,
    .lineHeight,
    .mouseWheelScrollSensitivity,
    .pixelRatio,
    .effectiveFullwidthCharacterWidth,
    .editorClassName,
    .fontFamily,
    .fontLigatures,
    .cursorBlinking,
    .cursorSmoothCaretAnimation,
    .cursorSurroundingLinesStyle,
    .cursorStyle,
    .effectiveCursorStyle,
    .multiCursorModifier,
    .occurrencesHighlight,
    .matchBrackets,
    .renderFinalNewline,
    .renderLineHighlight,
    .renderWhitespace,
    .experimentalWhitespaceRendering,
    .experimentalGpuAcceleration,
    .fullwidthCharacterWidth,
    .effectiveFullwidthCharacterWidth,
    .wordWrap,
    .wordWrapOverride1,
    .wordWrapOverride2,
    .showFoldingControls,
    .accessibilitySupport,
    .wrappingIndent,
    .padding,
    .minimap,
    .scrollbar,
    .lineNumbers,
    .guides,
    .find,
    .hover,
    .lightbulb,
    .stickyScroll,
    .rulers,
    .fontInfo,
    .layoutInfo,
    .wrappingInfo,
};

/// The comptime option id -> storage field map of `ComputedEditorOptions`.
///
/// Options that have not been ported yet fail to compile at the call site,
/// matching `OptionValueType` in `editorOptions.zig`.
pub fn optionField(comptime option: EditorOption) []const u8 {
    return switch (option) {
        .allowOverflow => "allow_overflow",
        .columnSelection => "column_selection",
        .codeLens => "code_lens",
        .dragAndDrop => "drag_and_drop",
        .linkedEditing => "linked_editing",
        .renameOnType => "rename_on_type",
        .colorDecorators => "color_decorators",
        .colorDecoratorsLimit => "color_decorators_limit",
        .unusualLineTerminators => "unusual_line_terminators",
        .defaultColorDecorators => "default_color_decorators",
        .colorDecoratorsActivatedOn => "color_decorators_activated_on",
        .formatOnPaste => "format_on_paste",
        .autoIndent => "auto_indent",
        .autoIndentOnPaste => "auto_indent_on_paste",
        .autoIndentOnPasteWithinString => "auto_indent_on_paste_within_string",
        .definitionLinkOpensInPeek => "definition_link_opens_in_peek",
        .contextmenu => "contextmenu",
        .selectionHighlight => "selection_highlight",
        .selectionHighlightMultiline => "selection_highlight_multiline",
        .selectionHighlightMaxLength => "selection_highlight_max_length",
        .selectedTextMatchMode => "selected_text_match_mode",
        .formatOnType => "format_on_type",
        .occurrencesHighlightFromAllProviders => "occurrences_highlight_from_all_providers",
        .disableLayerHinting => "disable_layer_hinting",
        .disableMonospaceOptimizations => "disable_monospace_optimizations",
        .doubleClickSelectsBlock => "double_click_selects_block",
        .fixedOverflowWidgets => "fixed_overflow_widgets",
        .glyphMargin => "glyph_margin",
        .hideCursorInOverviewRuler => "hide_cursor_in_overview_ruler",
        .inertialScroll => "inertial_scroll",
        .overviewRulerBorder => "overview_ruler_border",
        .readOnly => "read_only",
        .renderControlCharacters => "render_control_characters",
        .renderLineHighlightOnlyWhenFocus => "render_line_highlight_only_when_focus",
        .renderValidationDecorations => "render_validation_decorations",
        .roundedSelection => "rounded_selection",
        .scrollBeyondLastLine => "scroll_beyond_last_line",
        .scrollOnMiddleClick => "scroll_on_middle_click",
        .scrollPredominantAxis => "scroll_predominant_axis",
        .selectionClipboard => "selection_clipboard",
        .selectOnLineNumbers => "select_on_line_numbers",
        .tabFocusMode => "tab_focus_mode",
        .wordWrapIndicator => "word_wrap_indicator",
        .quickSuggestions => "quick_suggestions",
        .showDeprecated => "show_deprecated",
        .quickSuggestionsDelay => "quick_suggestions_delay",
        .suggestOnTriggerCharacters => "suggest_on_trigger_characters",
        .acceptSuggestionOnEnter => "accept_suggestion_on_enter",
        .acceptSuggestionOnCommitCharacter => "accept_suggestion_on_commit_character",
        .folding => "folding",
        .foldingStrategy => "folding_strategy",
        .foldingHighlight => "folding_highlight",
        .foldingImportsByDefault => "folding_imports_by_default",
        .foldingMaximumRegions => "folding_maximum_regions",
        .parameterHints => "parameter_hints",
        .inlayHints => "inlay_hints",
        .effectiveEditContext => "effective_edit_context",
        .effectiveAllowVariableFonts => "effective_allow_variable_fonts",
        .allowVariableLineHeights => "allow_variable_line_heights",
        .allowVariableFonts => "allow_variable_fonts",
        .allowVariableFontsInAccessibilityMode => "allow_variable_fonts_in_accessibility_mode",

        .cursorHeight => "cursor_height",
        .cursorSurroundingLines => "cursor_surrounding_lines",
        .cursorWidth => "cursor_width",
        .lineNumbersMinChars => "line_numbers_min_chars",
        .occurrencesHighlightDelay => "occurrences_highlight_delay",
        .overviewRulerLanes => "overview_ruler_lanes",
        .revealHorizontalRightPadding => "reveal_horizontal_right_padding",
        .scrollBeyondLastColumn => "scroll_beyond_last_column",
        .stopRenderingLineAfter => "stop_rendering_line_after",
        .wordWrapColumn => "word_wrap_column",

        .fastScrollSensitivity => "fast_scroll_sensitivity",
        .fontSize => "font_size",
        .lineDecorationsWidth => "line_decorations_width",
        .lineHeight => "line_height",
        .mouseWheelScrollSensitivity => "mouse_wheel_scroll_sensitivity",
        .pixelRatio => "pixel_ratio",

        .editorClassName => "editor_class_name",
        .fontFamily => "font_family",
        .fontLigatures => "font_ligatures",

        .cursorBlinking => "cursor_blinking",
        .cursorSmoothCaretAnimation => "cursor_smooth_caret_animation",
        .cursorSurroundingLinesStyle => "cursor_surrounding_lines_style",
        .cursorStyle, .effectiveCursorStyle => if (option == .cursorStyle) "cursor_style" else "effective_cursor_style",
        .multiCursorModifier => "multi_cursor_modifier",
        .occurrencesHighlight => "occurrences_highlight",
        .matchBrackets => "match_brackets",
        .renderFinalNewline => "render_final_newline",
        .renderLineHighlight => "render_line_highlight",
        .renderWhitespace => "render_whitespace",
        .experimentalWhitespaceRendering => "experimental_whitespace_rendering",
        .experimentalGpuAcceleration => "experimental_gpu_acceleration",
        .fullwidthCharacterWidth, .effectiveFullwidthCharacterWidth => if (option == .fullwidthCharacterWidth) "fullwidth_character_width" else "effective_fullwidth_character_width",
        .wordWrap => "word_wrap",
        .wordWrapOverride1, .wordWrapOverride2 => if (option == .wordWrapOverride1) "word_wrap_override1" else "word_wrap_override2",
        .showFoldingControls => "show_folding_controls",
        .snippetSuggestions => "snippet_suggestions",
        .accessibilitySupport => "accessibility_support",
        .wrappingIndent => "wrapping_indent",

        .padding => "padding",
        .minimap => "minimap",
        .scrollbar => "scrollbar",
        .lineNumbers => "line_numbers",
        .guides => "guides",
        .find => "find",
        .hover => "hover",
        .lightbulb => "lightbulb",
        .stickyScroll => "sticky_scroll",
        .rulers => "rulers",
        .fontInfo => "font_info",
        .layoutInfo => "layout_info",
        .wrappingInfo => "wrapping_info",

        else => @compileError("editor option `" ++ @tagName(option) ++ "` has not been ported to ComputedEditorOptions yet"),
    };
}

/// Port of `ComputedEditorOptions`.
///
/// The field initializers are the upstream `EditorOptions` defaults; a host
/// that has no configuration service yet can use `init()` and then write the
/// values it supports.
pub const ComputedEditorOptions = struct {
    pub const SelectedTextMatchMode = editorOptions.SelectedTextMatchMode;
    allow_overflow: bool = true,
    column_selection: bool = false,
    disable_layer_hinting: bool = false,
    disable_monospace_optimizations: bool = false,
    double_click_selects_block: bool = true,
    fixed_overflow_widgets: bool = false,
    glyph_margin: bool = true,
    code_lens: bool = true,
    drag_and_drop: bool = true,
    linked_editing: bool = false,
    rename_on_type: bool = false,
    color_decorators: bool = true,
    color_decorators_limit: usize = 500,
    unusual_line_terminators: editorOptions.UnusualLineTerminators = .prompt,
    default_color_decorators: editorOptions.DefaultColorDecorators = .auto,
    color_decorators_activated_on: editorOptions.ColorDecoratorsActivatedOn = .clickAndHover,
    format_on_paste: bool = false,
    auto_indent: editorOptions.EditorAutoIndentStrategy = .Full,
    auto_indent_on_paste: bool = false,
    auto_indent_on_paste_within_string: bool = true,
    definition_link_opens_in_peek: bool = false,
    contextmenu: bool = true,
    selection_highlight: bool = true,
    selection_highlight_multiline: bool = false,
    inline_suggest_syntax_highlighting_enabled: bool = true,
    selection_highlight_max_length: usize = 200,
    selected_text_match_mode: SelectedTextMatchMode = .findOptions,
    format_on_type: bool = false,
    hide_cursor_in_overview_ruler: bool = false,
    inertial_scroll: bool = false,
    overview_ruler_border: bool = true,
    read_only: bool = false,
    render_control_characters: bool = true,
    render_line_highlight_only_when_focus: bool = false,
    rounded_selection: bool = true,
    scroll_beyond_last_line: bool = true,
    scroll_on_middle_click: bool = false,
    scroll_predominant_axis: bool = true,
    selection_clipboard: bool = builtin.os.tag == .linux,
    select_on_line_numbers: bool = true,
    tab_focus_mode: bool = false,
    word_wrap_indicator: bool = false,
    quick_suggestions: editorOptions.QuickSuggestionsOptions = .{},
    show_deprecated: bool = true,
    suggest_on_trigger_characters: bool = true,
    accept_suggestion_on_enter: bool = true,
    accept_suggestion_on_commit_character: bool = true,
    folding: bool = true,
    folding_strategy: editorOptions.FoldingStrategy = .auto,
    folding_highlight: bool = true,
    folding_imports_by_default: bool = false,
    folding_maximum_regions: i32 = 5000,
    parameter_hints: editorOptions.InternalParameterHintOptions = .{},
    inlay_hints: editorOptions.EditorInlayHintsOptions = .{},
    occurrences_highlight_from_all_providers: bool = false,
    effective_edit_context: bool = false,
    effective_allow_variable_fonts: bool = false,
    allow_variable_line_heights: bool = true,
    allow_variable_fonts: bool = true,
    allow_variable_fonts_in_accessibility_mode: bool = false,

    cursor_height: i32 = 0,
    cursor_surrounding_lines: i32 = 0,
    cursor_width: i32 = 0,
    line_numbers_min_chars: i32 = 5,
    occurrences_highlight_delay: i32 = 0,
    overview_ruler_lanes: i32 = 3,
    reveal_horizontal_right_padding: i32 = 15,
    scroll_beyond_last_column: i32 = 5,
    stop_rendering_line_after: i32 = 10000,
    quick_suggestions_delay: i32 = 10,
    word_wrap_column: i32 = 80,

    fast_scroll_sensitivity: f64 = 5,
    font_size: f64 = fontInfo.EDITOR_FONT_DEFAULTS.fontSize,
    line_decorations_width: f64 = 10,
    line_height: f64 = fontInfo.EDITOR_FONT_DEFAULTS.lineHeight,
    mouse_wheel_scroll_sensitivity: f64 = 1,
    pixel_ratio: f64 = 1,
    fullwidth_character_width: FullwidthCharacterWidth = .font,
    effective_fullwidth_character_width: FullwidthCharacterWidth = .font,

    editor_class_name: []const u8 = "",
    font_family: []const u8 = fontInfo.EDITOR_FONT_DEFAULTS.fontFamily,
    font_ligatures: []const u8 = "\"liga\" off, \"calt\" off",

    cursor_blinking: TextEditorCursorBlinkingStyle = .Blink,
    cursor_smooth_caret_animation: CursorSmoothCaretAnimation = .off,
    cursor_surrounding_lines_style: CursorSurroundingLinesStyle = .default_,
    cursor_style: TextEditorCursorStyle = .Line,
    effective_cursor_style: TextEditorCursorStyle = .Line,
    multi_cursor_modifier: MultiCursorModifier = .alt_key,
    occurrences_highlight: editorOptions.OccurrencesHighlight = .single_file,
    match_brackets: editorOptions.MatchBrackets = .always,
    render_final_newline: RenderFinalNewline = if (builtin.os.tag == .linux) .dimmed else .on,
    render_validation_decorations: RenderValidationDecorations = .editable,
    render_line_highlight: RenderLineHighlight = .line,
    render_whitespace: RenderWhitespace = .selection,
    experimental_whitespace_rendering: ExperimentalWhitespaceRendering = .svg,
    experimental_gpu_acceleration: GpuAcceleration = .off,
    word_wrap: WordWrap = .off,
    word_wrap_override1: WordWrapOverride = .inherit,
    word_wrap_override2: WordWrapOverride = .inherit,
    show_folding_controls: ShowFoldingControls = .mouseover,
    snippet_suggestions: editorOptions.SnippetSuggestions = .@"inline",
    accessibility_support: AccessibilitySupport = .Unknown,
    wrapping_indent: WrappingIndent = .Same,

    padding: InternalEditorPaddingOptions = .{},
    minimap: EditorMinimapOptions = .{},
    scrollbar: InternalEditorScrollbarOptions = .{},
    line_numbers: InternalEditorRenderLineNumbersOptions = .{},
    guides: InternalGuidesOptions = .{},
    find: editorOptions.EditorFindOptions = .{},
    hover: editorOptions.EditorHoverOptions = .{},
    lightbulb: editorOptions.EditorLightbulbOptions = .{},
    sticky_scroll: EditorStickyScrollOptions = .{},
    rulers: []const editorOptions.IRulerOption = &.{},
    font_info: fontInfo.FontInfo = defaultFontInfo(),
    layout_info: EditorLayoutInfo = .{},
    wrapping_info: EditorWrappingInfo = .{},

    fn defaultFontInfo() fontInfo.FontInfo {
        return .{
            .pixelRatio = 1,
            .fontFamily = fontInfo.EDITOR_FONT_DEFAULTS.fontFamily,
            .fontWeight = fontInfo.EDITOR_FONT_DEFAULTS.fontWeight,
            .fontSize = fontInfo.EDITOR_FONT_DEFAULTS.fontSize,
            .fontFeatureSettings = "",
            .fontVariationSettings = "",
            .lineHeight = 0,
            .letterSpacing = 0,
            .isTrusted = false,
            .isMonospace = false,
            .typicalHalfwidthCharacterWidth = 0,
            .typicalFullwidthCharacterWidth = 0,
            .canUseHalfwidthRightwardsArrow = false,
            .spaceWidth = 0,
            .middotWidth = 0,
            .wsmiddotWidth = 0,
            .maxDigitWidth = 0,
        };
    }

    pub fn init() ComputedEditorOptions {
        return .{};
    }

    fn readField(context: *const anyopaque, option: EditorOption) *const anyopaque {
        const self: *const ComputedEditorOptions = @ptrCast(@alignCast(context));
        inline for (supported_options) |supported| {
            if (option == supported) {
                return @ptrCast(&@field(self, optionField(supported)));
            }
        }
        unreachable;
    }

    /// The `IComputedEditorOptions` view of this object.
    pub fn interface(self: *const ComputedEditorOptions) IComputedEditorOptions {
        return .{ .context = self, .read = readField };
    }

    /// Port of `ComputedEditorOptions.get`.
    pub fn get(self: *const ComputedEditorOptions, comptime option: EditorOption) OptionValueType(option) {
        return @field(self, optionField(option));
    }

    /// The Zig equivalent of upstream `_write` (used by tests and validation).
    pub fn set(self: *ComputedEditorOptions, comptime option: EditorOption, value: OptionValueType(option)) void {
        @field(self, optionField(option)) = value;
    }

    /// The Zig equivalent of upstream `_read`.
    pub fn read(self: *const ComputedEditorOptions, comptime option: EditorOption) OptionValueType(option) {
        return @field(self, optionField(option));
    }

    /// Port of `EditorOptionsUtil.computeOptions`, restricted to the options
    /// that depend on the environment (layout, wrapping and the effective
    /// cursor/edit-context values).
    pub fn compute(self: *ComputedEditorOptions, env: EditorLayoutInfoComputerEnv) void {
        self.pixel_ratio = env.pixel_ratio;

        // Negative `lineDecorationsWidth` values signal a multiple of the
        // typical half-width character width (upstream `EditorLineDecorationsWidth.compute`).
        if (self.line_decorations_width < 0) {
            self.line_decorations_width = std.math.clamp(
                @round(-self.line_decorations_width * env.typical_halfwidth_character_width),
                0,
                1000,
            );
        }

        self.layout_info = EditorLayoutInfoComputer.computeLayout(self.interface(), env);
        self.wrapping_info = .{
            .is_dominated_by_long_lines = env.is_dominated_by_long_lines,
            .is_word_wrap_minified = self.layout_info.is_word_wrap_minified,
            .is_viewport_wrapping = self.layout_info.is_viewport_wrapping,
            .wrapping_column = self.layout_info.wrapping_column,
        };
        self.effective_cursor_style = self.cursor_style;
        // Terminal: there is no DOM EditContext.
        self.effective_edit_context = false;
        self.effective_allow_variable_fonts = if (self.accessibility_support == .Enabled)
            self.allow_variable_fonts_in_accessibility_mode
        else
            self.allow_variable_fonts;
        self.effective_fullwidth_character_width = if (self.fullwidth_character_width == .two_cells and self.font_info.isMonospace)
            .two_cells
        else
            .font;
    }
};

test "ComputedEditorOptions exposes the supported options" {
    var options = ComputedEditorOptions.init();
    const view = options.interface();
    inline for (supported_options) |option| {
        _ = options.get(option);
        _ = options.read(option);
        _ = view.get(option);
    }
    try std.testing.expectEqual(@as(usize, 109), supported_options.len);
    try std.testing.expect(options.get(.colorDecorators));
    try std.testing.expectEqual(@as(usize, 500), options.get(.colorDecoratorsLimit));
    try std.testing.expectEqual(.auto, options.get(.defaultColorDecorators));
    try std.testing.expectEqual(.clickAndHover, options.get(.colorDecoratorsActivatedOn));
    try std.testing.expectEqual(.prompt, options.get(.unusualLineTerminators));
    try std.testing.expect(options.get(.dragAndDrop));
    try std.testing.expect(!options.get(.linkedEditing));
    try std.testing.expect(!options.get(.renameOnType));
    try std.testing.expectEqual(.Full, options.get(.autoIndent));
    try std.testing.expect(!options.get(.formatOnPaste));
    try std.testing.expect(!options.get(.autoIndentOnPaste));
    try std.testing.expect(options.get(.autoIndentOnPasteWithinString));
    try std.testing.expect(options.get(.selectionHighlight));
    try std.testing.expect(!options.get(.selectionHighlightMultiline));
    try std.testing.expectEqual(@as(usize, 200), options.get(.selectionHighlightMaxLength));
    try std.testing.expectEqual(.findOptions, options.get(.selectedTextMatchMode));
    try std.testing.expect(options.get(.contextmenu));
    try std.testing.expect(!options.get(.definitionLinkOpensInPeek));
    try std.testing.expect(options.get(.selectOnLineNumbers));
    try std.testing.expectEqual(editorOptions.FoldingStrategy.auto, options.get(.foldingStrategy));
    try std.testing.expect(options.get(.foldingHighlight));
    try std.testing.expect(!options.get(.foldingImportsByDefault));
    try std.testing.expectEqual(@as(i32, 5000), options.get(.foldingMaximumRegions));
    try std.testing.expect(options.get(.parameterHints).enabled);
    try std.testing.expect(options.get(.parameterHints).cycle);
    try std.testing.expectEqual(editorOptions.InlayHintsEnabled.on, options.get(.inlayHints).enabled);
    try std.testing.expectEqual(@as(usize, 43), options.get(.inlayHints).maximum_length);
    try std.testing.expect(options.get(.codeLens));
    try std.testing.expect(!options.get(.formatOnType));
    try std.testing.expectEqual(editorOptions.OccurrencesHighlight.single_file, options.get(.occurrencesHighlight));
    try std.testing.expectEqual(@as(i32, 0), options.get(.occurrencesHighlightDelay));
    try std.testing.expect(!options.get(.occurrencesHighlightFromAllProviders));
    try std.testing.expectEqual(editorOptions.EditorHoverOptions{}, options.get(.hover));
}
