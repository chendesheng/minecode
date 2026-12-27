// Port of `src/vs/editor/common/config/editorOptions.ts` (option value types,
// the `IComputedEditorOptions` interface and the layout/wrapping computers).
//
// Terminal adaptation: the option registry stores concrete Zig structs instead
// of TypeScript's type-erased option classes; `IComputedEditorOptions` exposes a
// runtime field pointer because Zig interfaces cannot carry the upstream generic
// `get<T>` method. The layout computer is otherwise a literal port.
const std = @import("std");
const fontInfo = @import("fontInfo.zig");
const scrollable = @import("../../../base/common/scrollable.zig");
const standaloneEnums = @import("../standalone/standaloneEnums.zig");

const AccessibilitySupport = standaloneEnums.AccessibilitySupport;
pub const RenderLineNumbersType = standaloneEnums.RenderLineNumbersType;
pub const RenderMinimap = standaloneEnums.RenderMinimap;
pub const TextEditorCursorBlinkingStyle = standaloneEnums.TextEditorCursorBlinkingStyle;
pub const TextEditorCursorStyle = standaloneEnums.TextEditorCursorStyle;

/// Host-scoped cursor colors for the terminal cell cursor. Each field is an
/// RGB triple; the primary cursor and the other cursors are separate so a
/// modal extension can mirror Helix's `ui.cursor.primary.*`/`ui.cursor.*`
/// theme scopes.
pub const TextEditorCursorColor = struct {
    foreground: [3]u8,
    background: [3]u8,
};

pub const TextEditorCursorColors = struct {
    primary: TextEditorCursorColor,
    secondary: TextEditorCursorColor,
    /// Keep a software block on the document while a prompt has the caret.
    paint_when_unfocused: bool = false,
};

const ScrollbarVisibility = scrollable.ScrollbarVisibility;

pub fn clampedInt(input: ?*const std.json.Value, default: i32, minimum: i32, maximum: i32) i32 {
    const value = input orelse return default;
    const number: f64 = switch (value.*) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        .number_string => |v| std.fmt.parseFloat(f64, v) catch return default,
        .string => |v| blk: {
            const trimmed = std.mem.trimStart(u8, v, " \t\r\n");
            if (trimmed.len == 0) return default;
            var end: usize = if (trimmed[0] == '-' or trimmed[0] == '+') 1 else 0;
            const start = end;
            while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) end += 1;
            if (end == start) return default;
            break :blk std.fmt.parseFloat(f64, trimmed[0..end]) catch return default;
        },
        else => return default,
    };
    if (std.math.isNan(number)) return default;
    return @intFromFloat(@max(@as(f64, @floatFromInt(minimum)), @min(@as(f64, @floatFromInt(maximum)), number)));
}

// Configuration options for auto indentation in the editor
pub const EditorAutoIndentStrategy = enum(u8) { None = 0, Keep = 1, Brackets = 2, Advanced = 3, Full = 4 };

// Configuration options for auto-surround behavior.
pub const EditorAutoSurroundStrategy = enum(u8) { never = 0, languageDefined = 1, quotes = 2, brackets = 3 };

// Configuration options for auto-closing brackets, quotes and comments.
pub const EditorAutoClosingStrategy = enum(u8) {
    always = 0,
    languageDefined = 1,
    beforeWhitespace = 2,
    never = 3,
};

// Configuration options for auto-closing delete/overtype behavior.
pub const EditorAutoClosingEditStrategy = enum(u8) { always = 0, auto = 1, never = 2 };

/// Describes how to indent wrapped lines.
pub const WrappingIndent = enum(u8) {
    /// No indentation => wrapped lines begin at column 1.
    None = 0,
    /// Same => wrapped lines get the same indentation as the parent.
    Same = 1,
    /// Indent => wrapped lines get +1 indentation toward the parent.
    Indent = 2,
    /// DeepIndent => wrapped lines get +2 indentation toward the parent.
    DeepIndent = 3,
};

/// All editor options.
///
/// The order of the members is significant: it is used as index into the
/// values array carried by `ConfigurationChangedEvent`.
pub const SelectedTextMatchMode = enum { findOptions, caseSensitive, caseInsensitive };

pub const EditorOption = enum(u8) {
    acceptSuggestionOnCommitCharacter,
    acceptSuggestionOnEnter,
    accessibilitySupport,
    accessibilityPageSize,
    allowOverflow,
    allowVariableLineHeights,
    allowVariableFonts,
    allowVariableFontsInAccessibilityMode,
    ariaLabel,
    ariaRequired,
    autoClosingBrackets,
    autoClosingComments,
    screenReaderAnnounceInlineSuggestion,
    autoClosingDelete,
    autoClosingOvertype,
    autoClosingQuotes,
    autoIndent,
    autoIndentOnPaste,
    autoIndentOnPasteWithinString,
    automaticLayout,
    autoSurround,
    bracketPairColorization,
    guides,
    codeLens,
    codeLensFontFamily,
    codeLensFontSize,
    colorDecorators,
    colorDecoratorsLimit,
    columnSelection,
    comments,
    contextmenu,
    copyWithSyntaxHighlighting,
    cursorBlinking,
    cursorSmoothCaretAnimation,
    cursorStyle,
    cursorSurroundingLines,
    cursorSurroundingLinesStyle,
    cursorWidth,
    cursorHeight,
    disableLayerHinting,
    disableMonospaceOptimizations,
    domReadOnly,
    dragAndDrop,
    dropIntoEditor,
    editContext,
    emptySelectionClipboard,
    experimentalGpuAcceleration,
    experimentalWhitespaceRendering,
    extraEditorClassName,
    fastScrollSensitivity,
    find,
    fixedOverflowWidgets,
    folding,
    foldingStrategy,
    foldingHighlight,
    foldingImportsByDefault,
    foldingMaximumRegions,
    unfoldOnClickAfterEndOfLine,
    fontFamily,
    fontInfo,
    fontLigatures,
    fontSize,
    fontWeight,
    fontVariations,
    formatOnPaste,
    formatOnType,
    glyphMargin,
    gotoLocation,
    hideCursorInOverviewRuler,
    hover,
    inDiffEditor,
    inlineSuggest,
    letterSpacing,
    lightbulb,
    lineDecorationsWidth,
    lineHeight,
    lineNumbers,
    lineNumbersMinChars,
    linkedEditing,
    links,
    markdownImages,
    matchBrackets,
    minimap,
    mouseStyle,
    mouseWheelScrollSensitivity,
    mouseWheelZoom,
    multiCursorMergeOverlapping,
    multiCursorModifier,
    mouseMiddleClickAction,
    multiCursorPaste,
    multiCursorLimit,
    occurrencesHighlight,
    occurrencesHighlightDelay,
    occurrencesHighlightFromAllProviders,
    overtypeCursorStyle,
    overtypeOnPaste,
    overviewRulerBorder,
    overviewRulerLanes,
    padding,
    pasteAs,
    parameterHints,
    peekWidgetDefaultFocus,
    placeholder,
    definitionLinkOpensInPeek,
    quickSuggestions,
    quickSuggestionsDelay,
    readOnly,
    readOnlyMessage,
    renameOnType,
    renderRichScreenReaderContent,
    renderControlCharacters,
    renderFinalNewline,
    renderLineHighlight,
    renderLineHighlightOnlyWhenFocus,
    renderValidationDecorations,
    renderWhitespace,
    revealHorizontalRightPadding,
    roundedSelection,
    rulers,
    scrollbar,
    scrollBeyondLastColumn,
    scrollBeyondLastLine,
    scrollPredominantAxis,
    selectionClipboard,
    selectionHighlight,
    selectionHighlightMaxLength,
    selectionHighlightMultiline,
    selectedTextMatchMode,
    selectOnLineNumbers,
    showFoldingControls,
    showUnused,
    snippetSuggestions,
    smartSelect,
    smoothScrolling,
    stickyScroll,
    stickyTabStops,
    stopRenderingLineAfter,
    suggest,
    suggestFontSize,
    suggestLineHeight,
    suggestOnTriggerCharacters,
    suggestSelection,
    tabCompletion,
    tabIndex,
    trimWhitespaceOnDelete,
    unicodeHighlighting,
    unusualLineTerminators,
    useShadowDOM,
    useTabStops,
    wordBreak,
    wordSegmenterLocales,
    wordSeparators,
    wordWrap,
    wordWrapBreakAfterCharacters,
    wordWrapBreakBeforeCharacters,
    wordWrapColumn,
    wordWrapOverride1,
    wordWrapOverride2,
    wrappingIndent,
    wrappingStrategy,
    showDeprecated,
    inertialScroll,
    inlayHints,
    wrapOnEscapedLineFeeds,
    wordWrapIndicator,
    effectiveCursorStyle,
    editorClassName,
    pixelRatio,
    tabFocusMode,
    layoutInfo,
    wrappingInfo,
    defaultColorDecorators,
    colorDecoratorsActivatedOn,
    inlineCompletionsAccessibilityVerbose,
    effectiveEditContext,
    scrollOnMiddleClick,
    effectiveAllowVariableFonts,
    doubleClickSelectsBlock,
    fullwidthCharacterWidth,
    effectiveFullwidthCharacterWidth,
};

/// An event describing that the configuration of the editor has changed.
pub const ConfigurationChangedEvent = struct {
    _values: []const bool,

    pub fn init(values: []const bool) ConfigurationChangedEvent {
        return .{ ._values = values };
    }

    pub fn hasChanged(self: ConfigurationChangedEvent, id: EditorOption) bool {
        return self._values[@backingInt(id)];
    }
};

//#region option value types

/// String values of `EditorOption.wordWrap` and friends.
pub const WordWrap = enum { off, on, word_wrap_column, bounded };

/// String values of `EditorOption.wordWrapOverride1`/`wordWrapOverride2`.
pub const WordWrapOverride = enum { inherit, off, on };

pub const RenderLineHighlight = enum { none, gutter, line, all };

pub const RenderWhitespace = enum { none, boundary, selection, trailing, all };

pub const FoldingStrategy = enum { auto, indentation };
pub const ShowFoldingControls = enum { always, never, mouseover };

pub const CursorSmoothCaretAnimation = enum { off, explicit, on };

pub const CursorSurroundingLinesStyle = enum { default_, all };

pub const RenderFinalNewline = enum { off, on, dimmed };

/// Upstream `editor.renderValidationDecorations`.
pub const RenderValidationDecorations = enum { editable, on, off };

pub const ExperimentalWhitespaceRendering = enum { svg, font, off };

pub const GpuAcceleration = enum { off, on };

/// Values of `EditorOption.fullwidthCharacterWidth` and its effective value.
pub const FullwidthCharacterWidth = enum { font, two_cells };

/// Upstream validates `'alt' | 'ctrlCmd'` into the pressed modifier key.
pub const MultiCursorModifier = enum { alt_key, meta_key, ctrl_key };

/// Upstream `editor.matchBrackets`.
pub const MatchBrackets = enum { always, near, never };

pub const MinimapAutohide = enum { none, mouseover, scroll };

pub const MinimapSide = enum { right, left };

pub const MinimapSize = enum { proportional, fill, fit };

pub const MinimapShowSlider = enum { always, mouseover };

pub const StickyScrollDefaultModel = enum { outline_model, folding_provider_model, indentation_model };

/// Upstream `boolean | 'active'` guide settings.
pub const GuideSetting = enum { off, on, active };

/// Upstream `boolean | 'always'` indentation highlight setting.
pub const GuideHighlightSetting = enum { off, on, always };

/// Upstream `editor.snippetSuggestions`.
pub const SnippetSuggestions = enum { top, bottom, @"inline", none };

/// Upstream `InternalQuickSuggestionsOptions`.
pub const QuickSuggestionsOptions = struct {
    other: bool = true,
    comments: bool = false,
    strings: bool = false,

    pub fn allows(self: QuickSuggestionsOptions, token_type: @import("../encodedTokenAttributes.zig").StandardTokenType) bool {
        return switch (token_type) {
            .Comment => self.comments,
            .String, .RegEx => self.strings,
            else => self.other,
        };
    }
};

/// Port of `InternalParameterHintOptions`.
pub const InlayHintsEnabled = enum { on, off, offUnlessPressed, onUnlessPressed };
/// Fixed terminal cells omit font family and font size; the other upstream
/// inlay-hint options govern visibility, padding and per-line label length.
pub const EditorInlayHintsOptions = struct { enabled: InlayHintsEnabled = .on, padding: bool = false, maximum_length: usize = 43 };

pub const InternalParameterHintOptions = struct { enabled: bool = true, cycle: bool = true };

/// Port of `InternalEditorRenderLineNumbersOptions`.
pub const RenderLineNumberFn = *const fn (line_number: usize) []const u8;
pub const InternalEditorRenderLineNumbersOptions = struct {
    render_type: RenderLineNumbersType = .On,
    render_fn: ?RenderLineNumberFn = null,
};

/// Port of `InternalEditorScrollbarOptions`.
pub const InternalEditorScrollbarOptions = struct {
    arrow_size: f64 = 11,
    vertical: ScrollbarVisibility = .Auto,
    horizontal: ScrollbarVisibility = .Auto,
    use_shadows: bool = true,
    vertical_has_arrows: bool = false,
    horizontal_has_arrows: bool = false,
    handle_mouse_wheel: bool = true,
    always_consume_mouse_wheel: bool = true,
    horizontal_scrollbar_size: f64 = 12,
    horizontal_slider_size: f64 = 12,
    vertical_scrollbar_size: f64 = 14,
    vertical_slider_size: f64 = 14,
    scroll_by_page: bool = false,
    ignore_horizontal_scrollbar_in_content_height: bool = false,
};

/// Port of `EditorMinimapOptions` (upstream `Readonly<Required<...>>`).
pub const EditorMinimapOptions = struct {
    enabled: bool = true,
    autohide: MinimapAutohide = .none,
    side: MinimapSide = .right,
    size: MinimapSize = .proportional,
    show_slider: MinimapShowSlider = .mouseover,
    render_characters: bool = true,
    max_column: f64 = 120,
    scale: f64 = 1,
    show_region_section_headers: bool = true,
    show_mark_section_headers: bool = true,
    mark_section_header_regex: []const u8 = "\\bMARK:\\s*(?<separator>\\-?)\\s*(?<label>.*)$",
    section_header_font_size: f64 = 9,
    section_header_letter_spacing: f64 = 1,
};

/// Port of `InternalEditorPaddingOptions`.
pub const InternalEditorPaddingOptions = struct {
    top: f64 = 0,
    bottom: f64 = 0,
};

pub const OccurrencesHighlight = enum { off, single_file, multi_file };

pub const EditorFindOptions = struct {
    pub const SeedSearchString = enum { never, always, selection };
    pub const AutoFindInSelection = enum { never, always, multiline };
    pub const History = enum { never, workspace };

    cursor_move_on_type: bool = true,
    find_on_type: bool = true,
    seed_search_string_from_selection: SeedSearchString = .always,
    auto_find_in_selection: AutoFindInSelection = .never,
    global_find_clipboard: bool = false,
    add_extra_space_on_top: bool = true,
    loop: bool = true,
    close_on_result: bool = false,
    history: History = .workspace,
    replace_history: History = .workspace,
};

/// Port of `EditorHoverOptions` and the pinned defaults in EditorHover.
pub const EditorHoverOptions = struct {
    pub const Enabled = enum { on, off, on_keyboard_modifier };
    enabled: Enabled = .on,
    delay: i32 = 300,
    hiding_delay: i32 = 300,
    sticky: bool = true,
    above: bool = true,
    show_long_line_warning: bool = true,
};

/// Port of `EditorLightbulbOptions` (upstream `onCode` default).
pub const EditorLightbulbOptions = struct {
    pub const Enabled = enum { off, on, on_code };
    enabled: Enabled = .on_code,
};

/// Port of `EditorStickyScrollOptions`.
pub const EditorStickyScrollOptions = struct {
    enabled: bool = true,
    max_line_count: f64 = 5,
    default_model: StickyScrollDefaultModel = .outline_model,
    scroll_with_editor: bool = true,
};

/// Port of `InternalGuidesOptions`.
pub const InternalGuidesOptions = struct {
    bracket_pairs: GuideSetting = .off,
    bracket_pairs_horizontal: GuideSetting = .active,
    highlight_active_bracket_pair: bool = true,
    indentation: bool = true,
    highlight_active_indentation: GuideHighlightSetting = .on,
};

/// Port of `IRulerOption`.
pub const IRulerOption = struct {
    column: f64,
    color: ?[]const u8,
};

/// Port of `EditorWrappingInfo`.
pub const EditorWrappingInfo = struct {
    is_dominated_by_long_lines: bool = false,
    is_word_wrap_minified: bool = false,
    is_viewport_wrapping: bool = false,
    wrapping_column: f64 = -1,
};

/// Port of `OverviewRulerPosition`.
pub const OverviewRulerPosition = struct {
    width: f64 = 0,
    height: f64 = 0,
    top: f64 = 0,
    right: f64 = 0,
};

/// Port of `EditorMinimapLayoutInfo`.
pub const EditorMinimapLayoutInfo = struct {
    render_minimap: RenderMinimap = .None,
    minimap_left: f64 = 0,
    minimap_width: f64 = 0,
    minimap_height_is_editor_height: bool = false,
    minimap_is_sampling: bool = false,
    minimap_scale: f64 = 1,
    minimap_line_height: f64 = 1,
    minimap_canvas_inner_width: f64 = 0,
    minimap_canvas_inner_height: f64 = 0,
    minimap_canvas_outer_width: f64 = 0,
    minimap_canvas_outer_height: f64 = 0,
};

/// Port of `EditorLayoutInfo`.
pub const EditorLayoutInfo = struct {
    width: f64 = 0,
    height: f64 = 0,
    glyph_margin_left: f64 = 0,
    glyph_margin_width: f64 = 0,
    glyph_margin_decoration_lane_count: f64 = 0,
    line_numbers_left: f64 = 0,
    line_numbers_width: f64 = 0,
    decorations_left: f64 = 0,
    decorations_width: f64 = 0,
    content_left: f64 = 0,
    content_width: f64 = 0,
    minimap: EditorMinimapLayoutInfo = .{},
    viewport_column: f64 = 0,
    is_word_wrap_minified: bool = false,
    is_viewport_wrapping: bool = false,
    wrapping_column: f64 = -1,
    vertical_scrollbar_width: f64 = 0,
    horizontal_scrollbar_height: f64 = 0,
    overview_ruler: OverviewRulerPosition = .{},
};

// Upstream options declare their public schema next to the option id. A
// sparse registry is the Zig equivalent of editorOptionsRegistry: an empty
// entry denotes an internal or not-yet-supported public option. The workbench
// consumes these schemas through editorConfigurationSchema, never a second
// list maintained by the Settings UI.
const PropertySchema = @import("../../../platform/configuration/common/configurationRegistry.zig").PropertySchema;

// EditorStringOption and EditorFontSize. A terminal can expose these schemas
// only when the embedding window owns the actual font grid.
pub const desktop_font_options = [_]PropertySchema{
    .{ .key = "editor.fontFamily", .value_type = "string", .default = .{ .string = fontInfo.EDITOR_FONT_DEFAULTS.fontFamily }, .description = "Controls the font family.", .scope = .LANGUAGE_OVERRIDABLE },
    .{ .key = "editor.fontSize", .value_type = "number", .minimum = 6, .maximum = 100, .default = .{ .integer = @intFromFloat(fontInfo.EDITOR_FONT_DEFAULTS.fontSize) }, .description = "Controls the font size in pixels.", .scope = .LANGUAGE_OVERRIDABLE },
};

pub fn validatedFontSize(input: ?*const std.json.Value) f64 {
    const default = fontInfo.EDITOR_FONT_DEFAULTS.fontSize;
    const value = input orelse return default;
    const number: f64 = switch (value.*) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        .string, .number_string => |v| blk: {
            // JS parseFloat consumes the longest decimal prefix.
            const s = std.mem.trimStart(u8, v, " \t\r\n");
            var i: usize = if (s.len > 0 and (s[0] == '-' or s[0] == '+')) 1 else 0;
            if (std.mem.startsWith(u8, s[i..], "Infinity")) return if (s[0] == '-') 6 else 100;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            if (i < s.len and s[i] == '.') {
                i += 1;
                while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            }
            if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
                var end = i + 1;
                if (end < s.len and (s[end] == '-' or s[end] == '+')) end += 1;
                if (end < s.len and std.ascii.isDigit(s[end])) {
                    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
                    i = end;
                }
            }
            break :blk std.fmt.parseFloat(f64, s[0..i]) catch return default;
        },
        else => return default,
    };
    return if (number == 0 or std.math.isNan(number)) default else std.math.clamp(number, 6, 100);
}

test "EditorFontSize validates decimal prefixes, default and bounds" {
    try std.testing.expectEqual(fontInfo.EDITOR_FONT_DEFAULTS.fontSize, validatedFontSize(&.{ .integer = 0 }));
    try std.testing.expectEqual(fontInfo.EDITOR_FONT_DEFAULTS.fontSize, validatedFontSize(&.{ .string = "abc" }));
    try std.testing.expectEqual(13.5, validatedFontSize(&.{ .string = " 13.5px" }));
    try std.testing.expectEqual(6.0, validatedFontSize(&.{ .integer = -1 }));
    try std.testing.expectEqual(100.0, validatedFontSize(&.{ .integer = 200 }));
}

pub const editorOptionsRegistry = blk: {
    var schemas: [@typeInfo(EditorOption).@"enum".field_names.len][]const PropertySchema = @splat(&.{});
    schemas[@backingInt(EditorOption.acceptSuggestionOnCommitCharacter)] = &.{
        .{ .key = "editor.acceptSuggestionOnCommitCharacter", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "Controls whether suggestions should be accepted on commit characters. For example, in JavaScript, the semi-colon (`;`) can be a commit character that accepts a suggestion and types that character.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.acceptSuggestionOnEnter)] = &.{
        .{ .key = "editor.acceptSuggestionOnEnter", .value_type = "string", .default = .{ .string = "on" }, .enum_values = &.{ .{ .string = "on" }, .{ .string = "smart" }, .{ .string = "off" } }, .markdown_enum_descriptions = &.{ "", "Only accept a suggestion with `Enter` when it makes a textual change.", "" }, .markdown_description = "Controls whether suggestions should be accepted on `Enter`, in addition to `Tab`. Helps to avoid ambiguity between inserting new lines or accepting suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.bracketPairColorization)] = &.{
        .{ .key = "editor.bracketPairColorization.enabled", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "Controls whether bracket pair colorization is enabled or not. Use `#workbench.colorCustomizations#` to override the bracket highlight colors.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.bracketPairColorization.independentColorPoolPerBracketType", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether each bracket type has its own independent color pool.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.guides)] = &.{
        .{ .key = "editor.guides.bracketPairs", .value_type = "boolean", .value_types = &.{ "boolean", "string" }, .default = .{ .bool = false }, .enum_values = &.{ .{ .bool = true }, .{ .string = "active" }, .{ .bool = false } }, .enum_descriptions = &.{ "Enables bracket pair guides.", "Enables bracket pair guides only for the active bracket pair.", "Disables bracket pair guides." }, .description = "Controls whether bracket pair guides are enabled or not.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.guides.highlightActiveBracketPair", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor should highlight the active bracket pair.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.guides.highlightActiveIndentation", .value_type = "boolean", .value_types = &.{ "boolean", "string" }, .default = .{ .bool = true }, .enum_values = &.{ .{ .bool = true }, .{ .string = "always" }, .{ .bool = false } }, .enum_descriptions = &.{ "Highlights the active indent guide.", "Highlights the active indent guide even if bracket guides are highlighted.", "Do not highlight the active indent guide." }, .description = "Controls whether the editor should highlight the active indent guide.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.guides.indentation", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor should render indent guides.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.codeLens)] = &.{
        .{ .key = "editor.codeLens", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor shows CodeLens.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.dragAndDrop)] = &.{
        .{ .key = "editor.dragAndDrop", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor allows moving selections via drag and drop.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.scrollOnMiddleClick)] = &.{
        .{ .key = "editor.scrollOnMiddleClick", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether the editor scrolls when clicking the middle mouse button.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.linkedEditing)] = &.{
        .{ .key = "editor.linkedEditing", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether the editor has linked editing enabled. Related symbols, such as HTML tags, are updated while editing.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.renameOnType)] = &.{
        .{ .key = "editor.renameOnType", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether the editor auto renames on type. Deprecated, use editor.linkedEditing.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.colorDecorators)] = &.{
        .{ .key = "editor.colorDecorators", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor should render the inline color decorators and color picker.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.colorDecoratorsActivatedOn)] = &.{
        .{ .key = "editor.colorDecoratorsActivatedOn", .value_type = "string", .default = .{ .string = "clickAndHover" }, .enum_values = &.{ .{ .string = "clickAndHover" }, .{ .string = "hover" }, .{ .string = "click" } }, .description = "Controls the condition for showing a color picker from a color decorator.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.defaultColorDecorators)] = &.{
        .{ .key = "editor.defaultColorDecorators", .value_type = "string", .default = .{ .string = "auto" }, .enum_values = &.{ .{ .string = "auto" }, .{ .string = "always" }, .{ .string = "never" } }, .description = "Controls whether inline color decorators should be shown using the default document color provider.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.unicodeHighlighting)] = &.{
        .{ .key = "editor.unicodeHighlight.nonBasicASCII", .restricted = true, .value_type = "boolean", .value_types = &.{ "boolean", "string" }, .enum_values = &.{ .{ .bool = true }, .{ .bool = false }, .{ .string = "inUntrustedWorkspace" } }, .default = .{ .string = "inUntrustedWorkspace" }, .description = "Highlight all non-basic ASCII characters.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.unicodeHighlight.invisibleCharacters", .restricted = true, .value_type = "boolean", .default = .{ .bool = true }, .description = "Highlight characters that are invisible or reserve space.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.unicodeHighlight.ambiguousCharacters", .restricted = true, .value_type = "boolean", .default = .{ .bool = true }, .description = "Highlight characters that can be confused with more common characters.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.unicodeHighlight.includeComments", .restricted = true, .value_type = "boolean", .value_types = &.{ "boolean", "string" }, .enum_values = &.{ .{ .bool = true }, .{ .bool = false }, .{ .string = "inUntrustedWorkspace" } }, .default = .{ .string = "inUntrustedWorkspace" }, .description = "Include characters in comments when checking for Unicode highlights.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.unicodeHighlight.includeStrings", .restricted = true, .value_type = "boolean", .value_types = &.{ "boolean", "string" }, .enum_values = &.{ .{ .bool = true }, .{ .bool = false }, .{ .string = "inUntrustedWorkspace" } }, .default = .{ .bool = true }, .description = "Include characters in strings when checking for Unicode highlights.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.unicodeHighlight.allowedCharacters", .restricted = true, .value_type = "object", .default_json = "{}", .description = "Characters that are exempt from highlighting.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.unicodeHighlight.allowedLocales", .restricted = true, .value_type = "object", .default_json = "{\"_os\":true,\"_vscode\":true}", .description = "Unicode characters common in these locales are exempt from highlighting.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.minimap)] = &.{
        .{ .key = "editor.minimap.showRegionSectionHeaders", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether named regions are shown as section headers in the minimap.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.minimap.showMarkSectionHeaders", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether MARK comments are shown as section headers in the minimap.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.minimap.markSectionHeaderRegex", .value_type = "string", .default = .{ .string = @as(EditorMinimapOptions, .{}).mark_section_header_regex }, .description = "The regular expression for MARK comments must capture a named label and may capture a separator.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.unusualLineTerminators)] = &.{
        .{ .key = "editor.unusualLineTerminators", .value_type = "string", .default = .{ .string = "prompt" }, .enum_values = &.{ .{ .string = "auto" }, .{ .string = "off" }, .{ .string = "prompt" } }, .description = "Remove unusual line terminators that might cause problems.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.colorDecoratorsLimit)] = &.{
        .{ .key = "editor.colorDecoratorsLimit", .value_type = "integer", .default = .{ .integer = 500 }, .minimum = 1, .maximum = 1000000, .markdown_description = "Controls the max number of color decorators that can be rendered in an editor at once.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.columnSelection)] = &.{
        .{ .key = "editor.columnSelection", .value_type = "boolean", .default = .{ .bool = false }, .description = "Enable that the selection with the mouse and keys is doing column selection.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.cursorBlinking)] = &.{
        .{ .key = "editor.cursorBlinking", .value_type = "string", .default = .{ .string = "blink" }, .enum_values = &.{ .{ .string = "blink" }, .{ .string = "smooth" }, .{ .string = "phase" }, .{ .string = "expand" }, .{ .string = "solid" } }, .description = "Control the cursor animation style.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.cursorStyle)] = &.{
        .{ .key = "editor.cursorStyle", .value_type = "string", .default = .{ .string = "line" }, .enum_values = &.{ .{ .string = "line" }, .{ .string = "block" }, .{ .string = "underline" }, .{ .string = "line-thin" }, .{ .string = "block-outline" }, .{ .string = "underline-thin" } }, .description = "Controls the cursor style in insert input mode.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.emptySelectionClipboard)] = &.{
        .{ .key = "editor.emptySelectionClipboard", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether copying without a selection copies the current line.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.find)] = &.{
        .{ .key = "editor.find.addExtraSpaceOnTop", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the Find Widget should add extra lines on top of the editor. When true, you can scroll beyond the first line when the Find Widget is visible.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.find.autoFindInSelection", .value_type = "string", .default = .{ .string = "never" }, .enum_values = &.{ .{ .string = "never" }, .{ .string = "always" }, .{ .string = "multiline" } }, .enum_descriptions = &.{ "Never turn on Find in Selection automatically (default).", "Always turn on Find in Selection automatically.", "Turn on Find in Selection automatically when multiple lines of content are selected." }, .description = "Controls the condition for turning on Find in Selection automatically.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.find.closeOnResult", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether the Find Widget closes after an explicit find navigation command lands on a result.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.find.cursorMoveOnType", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the cursor should jump to find matches while typing.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.find.findOnType", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the Find Widget should search as you type.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.find.history", .value_type = "string", .default = .{ .string = "workspace" }, .enum_values = &.{ .{ .string = "never" }, .{ .string = "workspace" } }, .enum_descriptions = &.{ "Do not store search history from the find widget.", "Store search history across the active workspace" }, .description = "Controls how the find widget history should be stored", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.find.loop", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the search automatically restarts from the beginning (or the end) when no further matches can be found.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.find.replaceHistory", .value_type = "string", .default = .{ .string = "workspace" }, .enum_values = &.{ .{ .string = "never" }, .{ .string = "workspace" } }, .enum_descriptions = &.{ "Do not store history from the replace widget.", "Store replace history across the active workspace" }, .description = "Controls how the replace widget history should be stored", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.find.seedSearchStringFromSelection", .value_type = "string", .default = .{ .string = "always" }, .enum_values = &.{ .{ .string = "never" }, .{ .string = "always" }, .{ .string = "selection" } }, .enum_descriptions = &.{ "Never seed search string from the editor selection.", "Always seed search string from the editor selection, including word at cursor position.", "Only seed search string from the editor selection." }, .description = "Controls whether the search string in the Find Widget is seeded from the editor selection.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.folding)] = &.{
        .{ .key = "editor.folding", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor has code folding enabled.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.foldingStrategy)] = &.{
        .{ .key = "editor.foldingStrategy", .value_type = "string", .default = .{ .string = "auto" }, .enum_values = &.{ .{ .string = "auto" }, .{ .string = "indentation" } }, .enum_descriptions = &.{ "Use a language-specific folding strategy if available, else the indentation-based one.", "Use the indentation-based folding strategy." }, .description = "Controls the strategy for computing folding ranges.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.foldingHighlight)] = &.{
        .{ .key = "editor.foldingHighlight", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor should highlight folded ranges.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.foldingImportsByDefault)] = &.{
        .{ .key = "editor.foldingImportsByDefault", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether the editor automatically collapses import ranges.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.foldingMaximumRegions)] = &.{
        .{ .key = "editor.foldingMaximumRegions", .value_type = "integer", .default = .{ .integer = 5000 }, .minimum = 10, .maximum = 65000, .description = "The maximum number of foldable regions. Increasing this value may result in the editor becoming less responsive when the current source has a large number of foldable regions.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.formatOnPaste)] = &.{
        .{ .key = "editor.formatOnPaste", .value_type = "boolean", .default = .{ .bool = false }, .description = "Format pasted text when a range formatter is available.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.autoIndent)] = &.{
        .{ .key = "editor.autoIndent", .value_type = "string", .default = .{ .string = "full" }, .enum_values = &.{ .{ .string = "none" }, .{ .string = "keep" }, .{ .string = "brackets" }, .{ .string = "advanced" }, .{ .string = "full" } }, .description = "Control automatic indentation when typing, pasting, moving or indenting lines.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.autoIndentOnPaste)] = &.{
        .{ .key = "editor.autoIndentOnPaste", .value_type = "boolean", .default = .{ .bool = false }, .description = "Adjust indentation when pasting text.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.autoIndentOnPasteWithinString)] = &.{
        .{ .key = "editor.autoIndentOnPasteWithinString", .value_type = "boolean", .default = .{ .bool = true }, .description = "Adjust indentation when pasting into strings.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.definitionLinkOpensInPeek)] = &.{
        .{ .key = "editor.definitionLinkOpensInPeek", .value_type = "boolean", .default = .{ .bool = false }, .description = "Open Go to Definition mouse gestures in a peek editor.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.contextmenu)] = &.{
        .{ .key = "editor.contextmenu", .value_type = "boolean", .default = .{ .bool = true }, .description = "Enable the editor context menu.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.selectionHighlight)] = &.{
        .{ .key = "editor.selectionHighlight", .value_type = "boolean", .default = .{ .bool = true }, .description = "Highlight matches of the current selection.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.selectionHighlightMultiline)] = &.{
        .{ .key = "editor.selectionHighlightMultiline", .value_type = "boolean", .default = .{ .bool = false }, .description = "Highlight selection matches across multiple lines.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.selectionHighlightMaxLength)] = &.{
        .{ .key = "editor.selectionHighlightMaxLength", .value_type = "integer", .default = .{ .integer = 200 }, .minimum = 0, .description = "Maximum selection length to highlight. Zero removes the limit.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.selectedTextMatchMode)] = &.{
        .{ .key = "editor.selectedTextMatchMode", .value_type = "string", .default = .{ .string = "findOptions" }, .enum_values = &.{ .{ .string = "findOptions" }, .{ .string = "caseSensitive" }, .{ .string = "caseInsensitive" } }, .description = "Match selected text using the Find settings or an explicit case mode.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.formatOnType)] = &.{
        .{ .key = "editor.formatOnType", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether the editor should automatically format the line after typing.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.glyphMargin)] = &.{
        .{ .key = "editor.glyphMargin", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor should render the vertical glyph margin. Glyph margin is mostly used for debugging.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.hideCursorInOverviewRuler)] = &.{
        .{ .key = "editor.hideCursorInOverviewRuler", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether the cursor should be hidden in the overview ruler.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.hover)] = &.{
        .{ .key = "editor.hover.above", .value_type = "boolean", .default = .{ .bool = true }, .description = "Prefer showing hovers above the line, if there's space.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.hover.delay", .value_type = "number", .default = .{ .integer = 300 }, .minimum = 0, .maximum = 10000, .description = "Controls the delay in milliseconds after which the hover is shown.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.hover.enabled", .value_type = "string", .default = .{ .string = "on" }, .enum_values = &.{ .{ .string = "on" }, .{ .string = "off" }, .{ .string = "onKeyboardModifier" } }, .markdown_enum_descriptions = &.{ "Hover is enabled.", "Hover is disabled.", "Hover is shown when holding `Control` or `Alt` (the opposite modifier of `#editor.multiCursorModifier#`)" }, .keywords = &.{ "hint", "info", "tooltip" }, .description = "Controls whether the hover is shown.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.hover.hidingDelay", .value_type = "integer", .default = .{ .integer = 300 }, .minimum = 0, .markdown_description = "Controls the delay in milliseconds after which the hover is hidden. Requires `#editor.hover.sticky#` to be enabled.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.hover.showLongLineWarning", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether long line warning hovers are shown, such as when tokenization is skipped or rendering is paused.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.hover.sticky", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the hover should remain visible when mouse is moved over it.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.inlineSuggest)] = &.{
        .{ .key = "editor.inlineSuggest.enabled", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether to automatically show inline suggestions in the editor.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.inlineSuggest.syntaxHighlightingEnabled", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether to show syntax highlighting for inline suggestions in the editor.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.lightbulb)] = &.{
        .{ .key = "editor.lightbulb.enabled", .value_type = "string", .default = .{ .string = "onCode" }, .enum_values = &.{ .{ .string = "off" }, .{ .string = "onCode" }, .{ .string = "on" } }, .enum_descriptions = &.{ "Disable the code action menu.", "Show the code action menu when the cursor is on lines with code.", "Show the code action menu when the cursor is on lines with code or on empty lines." }, .description = "Enables the Code Action lightbulb in the editor.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.lineNumbers)] = &.{
        .{ .key = "editor.lineNumbers", .value_type = "string", .default = .{ .string = "on" }, .enum_values = &.{ .{ .string = "off" }, .{ .string = "on" }, .{ .string = "relative" }, .{ .string = "interval" } }, .enum_descriptions = &.{ "Line numbers are not rendered.", "Line numbers are rendered as absolute number.", "Line numbers are rendered as distance in lines to cursor position.", "Line numbers are rendered every 10 lines." }, .description = "Controls the display of line numbers.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.matchBrackets)] = &.{
        .{ .key = "editor.matchBrackets", .value_type = "string", .default = .{ .string = "always" }, .enum_values = &.{ .{ .string = "always" }, .{ .string = "near" }, .{ .string = "never" } }, .description = "Highlight matching brackets.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.multiCursorModifier)] = &.{
        .{ .key = "editor.multiCursorModifier", .value_type = "string", .default = .{ .string = "alt" }, .enum_values = &.{ .{ .string = "ctrlCmd" }, .{ .string = "alt" } }, .markdown_enum_descriptions = &.{ "Maps to `Control` on Windows and Linux and to `Command` on macOS.", "Maps to `Alt` on Windows and Linux and to `Option` on macOS." }, .markdown_description = "The modifier to be used to add multiple cursors with the mouse. The Go to Definition and Open Link mouse gestures will adapt such that they do not conflict with the [multicursor modifier](https://code.visualstudio.com/docs/editor/codebasics#_multicursor-modifier).", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.occurrencesHighlight)] = &.{
        .{ .key = "editor.occurrencesHighlight", .value_type = "string", .default = .{ .string = "singleFile" }, .enum_values = &.{ .{ .string = "off" }, .{ .string = "singleFile" }, .{ .string = "multiFile" } }, .markdown_enum_descriptions = &.{ "Does not highlight occurrences.", "Highlights occurrences only in the current file.", "Experimental: Highlights occurrences across all valid open files." }, .markdown_description = "Controls whether occurrences should be highlighted across open files.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.occurrencesHighlightDelay)] = &.{
        .{ .key = "editor.occurrencesHighlightDelay", .value_type = "integer", .default = .{ .integer = 0 }, .tags = &.{"preview"}, .minimum = 0, .maximum = 2000, .description = "Controls the delay in milliseconds after which occurrences are highlighted.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.occurrencesHighlightFromAllProviders)] = &.{
        .{ .key = "editor.occurrencesHighlightFromAllProviders", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether single-document highlights from all matching providers are merged. When enabled, basic word-based highlighting is only used if no other provider matches.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.padding)] = &.{
        .{ .key = "editor.padding.bottom", .value_type = "number", .default = .{ .integer = 0 }, .minimum = 0, .maximum = 1000, .description = "Controls the amount of space between the bottom edge of the editor and the last line.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.padding.top", .value_type = "number", .default = .{ .integer = 0 }, .minimum = 0, .maximum = 1000, .description = "Controls the amount of space between the top edge of the editor and the first line.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.parameterHints)] = &.{
        .{ .key = "editor.parameterHints.cycle", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the parameter hints menu cycles or closes when reaching the end of the list.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.parameterHints.enabled", .value_type = "boolean", .default = .{ .bool = true }, .description = "Enables a pop-up that shows parameter documentation and type information as you type.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.quickSuggestions)] = &.{
        .{ .key = "editor.quickSuggestions", .value_type = "object", .value_types = &.{ "object", "boolean", "string" }, .default_json = "{\"other\":\"offWhenInlineCompletions\",\"comments\":\"off\",\"strings\":\"off\"}", .markdown_description = "Controls whether suggestions should automatically show up while typing in comments, strings, and other code. In the terminal, enabled quick suggestions use the suggest widget.", .any_of_json = "[{\"type\":\"boolean\"},{\"type\":\"string\",\"enum\":[\"on\",\"inline\",\"off\",\"offWhenInlineCompletions\"]},{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"other\":{\"anyOf\":[{\"type\":\"boolean\"},{\"type\":\"string\",\"enum\":[\"on\",\"inline\",\"off\",\"offWhenInlineCompletions\"]}],\"default\":\"offWhenInlineCompletions\"},\"comments\":{\"anyOf\":[{\"type\":\"boolean\"},{\"type\":\"string\",\"enum\":[\"on\",\"inline\",\"off\",\"offWhenInlineCompletions\"]}],\"default\":\"off\"},\"strings\":{\"anyOf\":[{\"type\":\"boolean\"},{\"type\":\"string\",\"enum\":[\"on\",\"inline\",\"off\",\"offWhenInlineCompletions\"]}],\"default\":\"off\"}}}]", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.quickSuggestionsDelay)] = &.{
        .{ .key = "editor.quickSuggestionsDelay", .value_type = "integer", .default = .{ .integer = 10 }, .minimum = 0, .maximum = 1073741824, .description = "Controls the delay in milliseconds after which quick suggestions will show up.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.renderControlCharacters)] = &.{
        .{ .key = "editor.renderControlCharacters", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor should render control characters.", .restricted = true, .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.renderFinalNewline)] = &.{
        .{ .key = "editor.renderFinalNewline", .value_type = "string", .default = if (@import("builtin").os.tag == .linux) .{ .string = "dimmed" } else .{ .string = "on" }, .enum_values = &.{ .{ .string = "off" }, .{ .string = "on" }, .{ .string = "dimmed" } }, .description = "Render last line number when the file ends with a newline.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.renderLineHighlight)] = &.{
        .{ .key = "editor.renderLineHighlight", .value_type = "string", .default = .{ .string = "line" }, .enum_values = &.{ .{ .string = "none" }, .{ .string = "gutter" }, .{ .string = "line" }, .{ .string = "all" } }, .enum_descriptions = &.{ "", "", "", "Highlights both the gutter and the current line." }, .description = "Controls how the editor should render the current line highlight.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.renderLineHighlightOnlyWhenFocus)] = &.{
        .{ .key = "editor.renderLineHighlightOnlyWhenFocus", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls if the editor should render the current line highlight only when the editor is focused.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.renderWhitespace)] = &.{
        .{ .key = "editor.renderWhitespace", .value_type = "string", .default = .{ .string = "selection" }, .enum_values = &.{ .{ .string = "none" }, .{ .string = "boundary" }, .{ .string = "selection" }, .{ .string = "trailing" }, .{ .string = "all" } }, .enum_descriptions = &.{ "", "Render whitespace characters except for single spaces between words.", "Render whitespace characters only on selected text.", "Render only trailing whitespace characters.", "" }, .description = "Controls how the editor should render whitespace characters.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.rulers)] = &.{
        .{ .key = "editor.rulers", .value_type = "array", .default_json = "[]", .description = "Render vertical rulers after a certain number of monospace characters. Use multiple values for multiple rulers. No rulers are drawn if array is empty.", .items_json = "{\"anyOf\":[{\"type\":\"number\"},{\"type\":\"object\",\"properties\":{\"column\":{\"type\":\"number\"}}}]}", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.scrollbar)] = &.{
        .{ .key = "editor.scrollbar.horizontal", .value_type = "string", .default = .{ .string = "auto" }, .enum_values = &.{ .{ .string = "auto" }, .{ .string = "visible" }, .{ .string = "hidden" } }, .enum_descriptions = &.{ "The horizontal scrollbar will be visible only when necessary.", "The horizontal scrollbar will always be visible.", "The horizontal scrollbar will always be hidden." }, .description = "Controls the visibility of the horizontal scrollbar.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.scrollbar.horizontalScrollbarSize", .value_type = "number", .default = .{ .integer = 12 }, .description = "The height of the horizontal scrollbar.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.scrollbar.scrollByPage", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls whether clicks scroll by page or jump to click position.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.scrollbar.vertical", .value_type = "string", .default = .{ .string = "auto" }, .enum_values = &.{ .{ .string = "auto" }, .{ .string = "visible" }, .{ .string = "hidden" } }, .enum_descriptions = &.{ "The vertical scrollbar will be visible only when necessary.", "The vertical scrollbar will always be visible.", "The vertical scrollbar will always be hidden." }, .description = "Controls the visibility of the vertical scrollbar.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.scrollbar.verticalScrollbarSize", .value_type = "number", .default = .{ .integer = 14 }, .description = "The width of the vertical scrollbar.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.scrollBeyondLastColumn)] = &.{
        .{ .key = "editor.scrollBeyondLastColumn", .value_type = "integer", .default = .{ .integer = 0 }, .minimum = 0, .maximum = 1073741824, .description = "Controls the number of extra characters beyond which the editor will scroll horizontally.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.scrollBeyondLastLine)] = &.{
        .{ .key = "editor.scrollBeyondLastLine", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether the editor will scroll beyond the last line.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.showFoldingControls)] = &.{
        .{ .key = "editor.showFoldingControls", .value_type = "string", .default = .{ .string = "mouseover" }, .enum_values = &.{ .{ .string = "always" }, .{ .string = "never" }, .{ .string = "mouseover" } }, .enum_descriptions = &.{ "Always show the folding controls.", "Never show the folding controls and reduce the gutter size.", "Only show the folding controls when the mouse is over the gutter." }, .description = "Controls when the folding controls on the gutter are shown.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.snippetSuggestions)] = &.{
        .{ .key = "editor.snippetSuggestions", .value_type = "string", .default = .{ .string = "inline" }, .enum_values = &.{ .{ .string = "top" }, .{ .string = "bottom" }, .{ .string = "inline" }, .{ .string = "none" } }, .enum_descriptions = &.{ "Show snippet suggestions on top of other suggestions.", "Show snippet suggestions below other suggestions.", "Show snippets suggestions with other suggestions.", "Do not show snippet suggestions." }, .description = "Controls whether snippets are shown with other suggestions and how they are sorted.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.stickyScroll)] = &.{
        .{ .key = "editor.stickyScroll.defaultModel", .value_type = "string", .default = .{ .string = "outlineModel" }, .enum_values = &.{ .{ .string = "outlineModel" }, .{ .string = "foldingProviderModel" }, .{ .string = "indentationModel" } }, .description = "Defines the model to use for determining which lines to stick. If the outline model does not exist, it will fall back on the folding provider model which falls back on the indentation model. This order is respected in all three cases.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.stickyScroll.enabled", .value_type = "boolean", .default = .{ .bool = true }, .description = "Shows the nested current scopes during the scroll at the top of the editor.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.stickyScroll.maxLineCount", .value_type = "number", .default = .{ .integer = 5 }, .minimum = 1, .maximum = 20, .description = "Defines the maximum number of sticky lines to show.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.stickyScroll.scrollWithEditor", .value_type = "boolean", .default = .{ .bool = true }, .description = "Enable scrolling of Sticky Scroll with the editor's horizontal scrollbar.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.suggest)] = &.{
        .{ .key = "editor.suggest.insertMode", .value_type = "string", .default = .{ .string = "insert" }, .enum_values = &.{ .{ .string = "insert" }, .{ .string = "replace" } }, .enum_descriptions = &.{ "Insert suggestion without overwriting text right of the cursor.", "Insert suggestion and overwrite text right of the cursor." }, .description = "Controls whether words are overwritten when accepting completions. Note that this depends on extensions opting into this feature.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.selectionMode", .value_type = "string", .default = .{ .string = "always" }, .enum_values = &.{ .{ .string = "always" }, .{ .string = "never" }, .{ .string = "whenTriggerCharacter" }, .{ .string = "whenQuickSuggestion" } }, .enum_descriptions = &.{ "Always select a suggestion when automatically triggering IntelliSense.", "Never select a suggestion when automatically triggering IntelliSense.", "Select a suggestion only when triggering IntelliSense from a trigger character.", "Select a suggestion only when triggering IntelliSense as you type." }, .markdown_description = "Controls whether a suggestion is selected when the widget shows. Note that this only applies to automatically triggered suggestions (`#editor.quickSuggestions#` and `#editor.suggestOnTriggerCharacters#`) and that a suggestion is always selected when explicitly invoked, e.g via `Ctrl+Space`.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showClasses", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `class`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showColors", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `color`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showConstants", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `constant`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showConstructors", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `constructor`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showDeprecated", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `deprecated`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showEnumMembers", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `enumMember`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showEnums", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `enum`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showEvents", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `event`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showFields", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `field`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showFiles", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `file`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showFolders", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `folder`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showFunctions", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `function`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showInterfaces", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `interface`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showIssues", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `issues`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showKeywords", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `keyword`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showMethods", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `method`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showModules", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `module`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showOperators", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `operator`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showProperties", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `property`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showReferences", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `reference`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showSnippets", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `snippet`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showInlineDetails", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether suggest details show inline with the label or only in the details widget.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showIcons", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether to show or hide icons in suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showStatusBar", .value_type = "boolean", .default = .{ .bool = false }, .description = "Controls the visibility of the status bar at the bottom of the suggest widget.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showStructs", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `struct`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showTypeParameters", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `typeParameter`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showUnits", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `unit`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showUsers", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `user`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showValues", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `value`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.suggest.showVariables", .value_type = "boolean", .default = .{ .bool = true }, .markdown_description = "When enabled IntelliSense shows `variable`-suggestions.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.suggestOnTriggerCharacters)] = &.{
        .{ .key = "editor.suggestOnTriggerCharacters", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether suggestions should automatically show up when typing trigger characters.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.wordWrap)] = &.{
        .{ .key = "editor.wordWrap", .value_type = "string", .default = .{ .string = "on" }, .enum_values = &.{ .{ .string = "off" }, .{ .string = "on" }, .{ .string = "wordWrapColumn" }, .{ .string = "bounded" } }, .markdown_enum_descriptions = &.{ "Lines will never wrap.", "Lines will wrap at the viewport width.", "Lines will wrap at `#editor.wordWrapColumn#`.", "Lines will wrap at the minimum of viewport and `#editor.wordWrapColumn#`." }, .description = "Controls how lines should wrap.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.wordWrapColumn)] = &.{
        .{ .key = "editor.wordWrapColumn", .value_type = "integer", .default = .{ .integer = 80 }, .minimum = 1, .maximum = 1073741824, .markdown_description = "Controls the wrapping column of the editor when `#editor.wordWrap#` is `wordWrapColumn` or `bounded`.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.wrappingIndent)] = &.{
        .{ .key = "editor.wrappingIndent", .value_type = "string", .default = .{ .string = "same" }, .enum_values = &.{ .{ .string = "none" }, .{ .string = "same" }, .{ .string = "indent" }, .{ .string = "deepIndent" } }, .enum_descriptions = &.{ "No indentation. Wrapped lines begin at column 1.", "Wrapped lines get the same indentation as the parent.", "Wrapped lines get +1 indentation toward the parent.", "Wrapped lines get +2 indentation toward the parent." }, .description = "Controls the indentation of wrapped lines.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.inlayHints)] = &.{
        .{ .key = "editor.inlayHints.enabled", .value_type = "string", .default = .{ .string = "on" }, .enum_values = &.{ .{ .string = "on" }, .{ .string = "onUnlessPressed" }, .{ .string = "offUnlessPressed" }, .{ .string = "off" } }, .markdown_enum_descriptions = &.{ "Inlay hints are enabled", "Inlay hints are showing by default and hide when holding Ctrl+Alt", "Inlay hints are hidden by default and show when holding Ctrl+Alt", "Inlay hints are disabled" }, .description = "Enables the inlay hints in the editor.", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.inlayHints.maximumLength", .value_type = "number", .default = .{ .integer = 43 }, .markdown_description = "Maximum overall length of inlay hints, for a single line, before they get truncated by the editor. Set to `0` to never truncate", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "editor.inlayHints.padding", .value_type = "boolean", .default = .{ .bool = false }, .description = "Enables the padding around the inlay hints in the editor.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.wordWrapIndicator)] = &.{
        .{ .key = "editor.wordWrapIndicator", .value_type = "boolean", .default = .{ .bool = false }, .markdown_description = "Controls whether an indicator is rendered at the wrapping column of lines that wrap. Only has an effect when `#editor.wordWrap#` is enabled.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.tabFocusMode)] = &.{
        .{ .key = "editor.tabFocusMode", .value_type = "boolean", .default = .{ .bool = false }, .markdown_description = "Controls whether the editor receives tabs or defers them to the workbench for navigation.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    schemas[@backingInt(EditorOption.doubleClickSelectsBlock)] = &.{
        .{ .key = "editor.doubleClickSelectsBlock", .value_type = "boolean", .default = .{ .bool = true }, .description = "Controls whether double-clicking next to a bracket or quote selects the content inside.", .scope = .LANGUAGE_OVERRIDABLE },
    };
    break :blk schemas;
};

/// The type returned by `IComputedEditorOptions.get` for each ported option.
///
/// Only the options consumed by the view stack are ported so far; asking for
/// any other option is a compile error rather than a silent default.
pub const UnusualLineTerminators = enum { auto, off, prompt };
pub const DefaultColorDecorators = enum { auto, always, never };
pub const ColorDecoratorsActivatedOn = enum { clickAndHover, hover, click };

pub fn OptionValueType(comptime option: EditorOption) type {
    return switch (option) {
        .dragAndDrop => bool,
        .linkedEditing => bool,
        .renameOnType => bool,
        .colorDecorators => bool,
        .colorDecoratorsLimit => usize,
        .unusualLineTerminators => UnusualLineTerminators,
        .defaultColorDecorators => DefaultColorDecorators,
        .colorDecoratorsActivatedOn => ColorDecoratorsActivatedOn,
        .autoIndent => EditorAutoIndentStrategy,
        .selectionHighlightMaxLength => usize,
        .selectedTextMatchMode => SelectedTextMatchMode,
        .quickSuggestions => QuickSuggestionsOptions,
        .allowOverflow,
        .columnSelection,
        .codeLens,
        .formatOnPaste,
        .autoIndentOnPaste,
        .autoIndentOnPasteWithinString,
        .definitionLinkOpensInPeek,
        .contextmenu,
        .selectionHighlight,
        .selectionHighlightMultiline,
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
        .roundedSelection,
        .scrollBeyondLastLine,
        .scrollOnMiddleClick,
        .scrollPredominantAxis,
        .selectionClipboard,
        .selectOnLineNumbers,
        .tabFocusMode,
        .wordWrapIndicator,
        .showDeprecated,
        .suggestOnTriggerCharacters,
        .acceptSuggestionOnEnter,
        .acceptSuggestionOnCommitCharacter,
        .folding,
        .foldingHighlight,
        .foldingImportsByDefault,
        .effectiveEditContext,
        .effectiveAllowVariableFonts,
        .allowVariableLineHeights,
        .allowVariableFonts,
        .allowVariableFontsInAccessibilityMode,
        => bool,

        .cursorHeight,
        .cursorSurroundingLines,
        .cursorWidth,
        .lineNumbersMinChars,
        .foldingMaximumRegions,
        .occurrencesHighlightDelay,
        .overviewRulerLanes,
        .revealHorizontalRightPadding,
        .scrollBeyondLastColumn,
        .stopRenderingLineAfter,
        .quickSuggestionsDelay,
        .wordWrapColumn,
        => i32,

        .fastScrollSensitivity,
        .fontSize,
        .lineDecorationsWidth,
        .lineHeight,
        .mouseWheelScrollSensitivity,
        .pixelRatio,
        => f64,

        .fullwidthCharacterWidth, .effectiveFullwidthCharacterWidth => FullwidthCharacterWidth,

        .editorClassName,
        .fontFamily,
        .fontLigatures,
        => []const u8,

        .cursorBlinking => TextEditorCursorBlinkingStyle,
        .cursorSmoothCaretAnimation => CursorSmoothCaretAnimation,
        .cursorSurroundingLinesStyle => CursorSurroundingLinesStyle,
        .cursorStyle, .effectiveCursorStyle => TextEditorCursorStyle,
        .multiCursorModifier => MultiCursorModifier,
        .occurrencesHighlight => OccurrencesHighlight,
        .matchBrackets => MatchBrackets,
        .renderFinalNewline => RenderFinalNewline,
        .renderValidationDecorations => RenderValidationDecorations,
        .renderLineHighlight => RenderLineHighlight,
        .renderWhitespace => RenderWhitespace,
        .experimentalWhitespaceRendering => ExperimentalWhitespaceRendering,
        .experimentalGpuAcceleration => GpuAcceleration,
        .wordWrap => WordWrap,
        .wordWrapOverride1, .wordWrapOverride2 => WordWrapOverride,
        .foldingStrategy => FoldingStrategy,
        .showFoldingControls => ShowFoldingControls,
        .snippetSuggestions => SnippetSuggestions,
        .accessibilitySupport => AccessibilitySupport,
        .wrappingIndent => WrappingIndent,

        .padding => InternalEditorPaddingOptions,
        .minimap => EditorMinimapOptions,
        .scrollbar => InternalEditorScrollbarOptions,
        .lineNumbers => InternalEditorRenderLineNumbersOptions,
        .guides => InternalGuidesOptions,
        .find => EditorFindOptions,
        .hover => EditorHoverOptions,
        .parameterHints => InternalParameterHintOptions,
        .inlayHints => EditorInlayHintsOptions,
        .lightbulb => EditorLightbulbOptions,
        .stickyScroll => EditorStickyScrollOptions,
        .rulers => []const IRulerOption,
        .fontInfo => fontInfo.FontInfo,
        .layoutInfo => EditorLayoutInfo,
        .wrappingInfo => EditorWrappingInfo,

        else => @compileError("editor option `" ++ @tagName(option) ++ "` has not been ported to editorOptions.zig yet"),
    };
}

/// Port of the `IComputedEditorOptions` interface.
///
/// Zig interfaces cannot carry generic methods, so the concrete
/// `ComputedEditorOptions` exposes the address of each option field and `get`
/// casts it back to the type declared by `OptionValueType`.
pub const IComputedEditorOptions = struct {
    context: *const anyopaque,
    read: *const fn (context: *const anyopaque, option: EditorOption) *const anyopaque,

    pub fn get(self: IComputedEditorOptions, comptime option: EditorOption) OptionValueType(option) {
        const value_ptr = self.read(self.context, option);
        return @as(*const OptionValueType(option), @ptrCast(@alignCast(value_ptr))).*;
    }
};

/// Port of `filterValidationDecorations`.
pub fn filterValidationDecorations(options: IComputedEditorOptions) bool {
    const render = options.get(.renderValidationDecorations);
    if (render == .editable) return options.get(.readOnly);
    return render != .on;
}

/// Port of `filterFontDecorations`.
pub fn filterFontDecorations(options: IComputedEditorOptions) bool {
    return !options.get(.effectiveAllowVariableFonts);
}

//#endregion

//#region layout info

/// Port of `ComputeOptionsMemory`.
pub const ComputeOptionsMemory = struct {
    stable_minimap_layout_input: ?MinimapLayoutInput = null,
    stable_fit_max_minimap_scale: f64 = 0,
    stable_fit_remaining_width: f64 = 0,
};

/// Port of `IMinimapLayoutInput`.
pub const MinimapLayoutInput = struct {
    outer_width: f64,
    outer_height: f64,
    line_height: f64,
    typical_halfwidth_character_width: f64,
    pixel_ratio: f64,
    scroll_beyond_last_line: bool,
    padding_top: f64,
    padding_bottom: f64,
    minimap: EditorMinimapOptions,
    vertical_scrollbar_width: f64,
    view_line_count: f64,
    remaining_width: f64,
    is_viewport_wrapping: bool,
};

/// Port of `EditorLayoutInfoComputerEnv`.
pub const EditorLayoutInfoComputerEnv = struct {
    memory: ?*ComputeOptionsMemory = null,
    outer_width: f64,
    outer_height: f64,
    is_dominated_by_long_lines: bool,
    line_height: f64,
    view_line_count: f64,
    line_numbers_digit_count: f64,
    typical_halfwidth_character_width: f64,
    max_digit_width: f64,
    pixel_ratio: f64,
    glyph_margin_decoration_lane_count: f64,
};

pub const ContainedMinimapLineCount = struct {
    typical_viewport_line_count: f64,
    extra_lines_before_first_line: f64,
    extra_lines_beyond_last_line: f64,
    desired_ratio: f64,
    minimap_line_count: f64,
};

pub const ContainedMinimapLineCountInput = struct {
    view_line_count: f64,
    scroll_beyond_last_line: bool,
    padding_top: f64,
    padding_bottom: f64,
    height: f64,
    line_height: f64,
    pixel_ratio: f64,
};

/// Port of `EditorLayoutInfoComputer`.
pub const EditorLayoutInfoComputer = struct {
    /// Upstream `MINIMAP_GUTTER_WIDTH`.
    pub const MINIMAP_GUTTER_WIDTH: f64 = 8;

    fn truncToInt(value: f64) i32 {
        const truncated = @trunc(value);
        if (truncated >= 2147483647.0) return std.math.maxInt(i32);
        if (truncated <= -2147483648.0) return std.math.minInt(i32);
        return @intFromFloat(truncated);
    }

    /// JavaScript's `value | 0`, used by upstream for dimensions and counts.
    fn toInt(value: f64) f64 {
        return @floatFromInt(truncToInt(value));
    }

    /// Port of `EditorLayoutInfoComputer.computeContainedMinimapLineCount`.
    pub fn computeContainedMinimapLineCount(input: ContainedMinimapLineCountInput) ContainedMinimapLineCount {
        const typical_viewport_line_count = input.height / input.line_height;
        const extra_lines_before_first_line = @floor(input.padding_top / input.line_height);
        var extra_lines_beyond_last_line = @floor(input.padding_bottom / input.line_height);
        if (input.scroll_beyond_last_line) {
            extra_lines_beyond_last_line = @max(extra_lines_beyond_last_line, typical_viewport_line_count - 1);
        }
        const desired_ratio = (extra_lines_before_first_line + input.view_line_count + extra_lines_beyond_last_line) /
            (input.pixel_ratio * input.height);
        const minimap_line_count = @floor(input.view_line_count / desired_ratio);
        return .{
            .typical_viewport_line_count = typical_viewport_line_count,
            .extra_lines_before_first_line = extra_lines_before_first_line,
            .extra_lines_beyond_last_line = extra_lines_beyond_last_line,
            .desired_ratio = desired_ratio,
            .minimap_line_count = minimap_line_count,
        };
    }

    /// Port of `EditorLayoutInfoComputer._computeMinimapScale`.
    pub fn computeMinimapScale(configured_scale: f64, pixel_ratio: f64) f64 {
        if (pixel_ratio >= 2) {
            return @round(configured_scale * 2);
        }
        return @max(configured_scale, @floor(configured_scale * pixel_ratio + 0.125));
    }

    fn couldUseMemory(input: *const MinimapLayoutInput, stable: *const MinimapLayoutInput) bool {
        return input.outer_height == stable.outer_height and
            input.line_height == stable.line_height and
            input.typical_halfwidth_character_width == stable.typical_halfwidth_character_width and
            input.pixel_ratio == stable.pixel_ratio and
            input.scroll_beyond_last_line == stable.scroll_beyond_last_line and
            input.padding_top == stable.padding_top and
            input.padding_bottom == stable.padding_bottom and
            input.minimap.enabled == stable.minimap.enabled and
            input.minimap.side == stable.minimap.side and
            input.minimap.size == stable.minimap.size and
            input.minimap.show_slider == stable.minimap.show_slider and
            input.minimap.render_characters == stable.minimap.render_characters and
            input.minimap.max_column == stable.minimap.max_column and
            input.minimap.scale == stable.minimap.scale and
            input.vertical_scrollbar_width == stable.vertical_scrollbar_width and
            input.is_viewport_wrapping == stable.is_viewport_wrapping;
    }

    /// Port of `EditorLayoutInfoComputer._computeMinimapLayout`.
    fn computeMinimapLayout(input: MinimapLayoutInput, memory: *ComputeOptionsMemory) EditorMinimapLayoutInfo {
        const outer_width = input.outer_width;
        const outer_height = input.outer_height;
        const pixel_ratio = input.pixel_ratio;

        if (!input.minimap.enabled) {
            return .{
                .render_minimap = .None,
                .minimap_left = 0,
                .minimap_width = 0,
                .minimap_height_is_editor_height = false,
                .minimap_is_sampling = false,
                .minimap_scale = 1,
                .minimap_line_height = 1,
                .minimap_canvas_inner_width = 0,
                .minimap_canvas_inner_height = @floor(pixel_ratio * outer_height),
                .minimap_canvas_outer_width = 0,
                .minimap_canvas_outer_height = outer_height,
            };
        }

        // Can use memory if only the `viewLineCount` and `remainingWidth` have changed.
        const could_use_memory = if (memory.stable_minimap_layout_input) |stable|
            couldUseMemory(&input, &stable)
        else
            false;

        const line_height = input.line_height;
        const typical_halfwidth_character_width = input.typical_halfwidth_character_width;
        const scroll_beyond_last_line = input.scroll_beyond_last_line;
        const minimap_render_characters = input.minimap.render_characters;
        var minimap_scale = computeMinimapScale(input.minimap.scale, pixel_ratio);
        const minimap_max_column = input.minimap.max_column;
        const minimap_size = input.minimap.size;
        const minimap_side = input.minimap.side;
        const vertical_scrollbar_width = input.vertical_scrollbar_width;
        const view_line_count = input.view_line_count;
        const remaining_width = input.remaining_width;
        const is_viewport_wrapping = input.is_viewport_wrapping;

        const base_char_height: f64 = if (minimap_render_characters) 2 else 3;
        var minimap_canvas_inner_height = @floor(pixel_ratio * outer_height);
        const minimap_canvas_outer_height = minimap_canvas_inner_height / pixel_ratio;
        var minimap_height_is_editor_height = false;
        var minimap_is_sampling = false;
        var minimap_line_height = base_char_height * minimap_scale;
        var minimap_char_width = minimap_scale / pixel_ratio;
        var minimap_width_multiplier: f64 = 1;

        if (minimap_size == .fill or minimap_size == .fit) {
            const contained = computeContainedMinimapLineCount(.{
                .view_line_count = view_line_count,
                .scroll_beyond_last_line = scroll_beyond_last_line,
                .padding_top = input.padding_top,
                .padding_bottom = input.padding_bottom,
                .height = outer_height,
                .line_height = line_height,
                .pixel_ratio = pixel_ratio,
            });
            // The ratio is intentionally not part of the layout to avoid the
            // layout changing all the time when doing sampling.
            const ratio = view_line_count / contained.minimap_line_count;

            if (ratio > 1) {
                minimap_height_is_editor_height = true;
                minimap_is_sampling = true;
                minimap_scale = 1;
                minimap_line_height = 1;
                minimap_char_width = minimap_scale / pixel_ratio;
            } else {
                var fit_becomes_fill = false;
                var max_minimap_scale = minimap_scale + 1;

                if (minimap_size == .fit) {
                    const effective_minimap_height = @ceil((contained.extra_lines_before_first_line + view_line_count + contained.extra_lines_beyond_last_line) * minimap_line_height);
                    if (is_viewport_wrapping and could_use_memory and remaining_width <= memory.stable_fit_remaining_width) {
                        // There is a loop when using `fit` and viewport wrapping:
                        // - view line count impacts minimap layout
                        // - minimap layout impacts viewport width
                        // - viewport width impacts view line count
                        // To break the loop, once we go to a smaller minimap
                        // scale, we try to stick with it.
                        fit_becomes_fill = true;
                        max_minimap_scale = memory.stable_fit_max_minimap_scale;
                    } else {
                        fit_becomes_fill = effective_minimap_height > minimap_canvas_inner_height;
                    }
                }

                if (minimap_size == .fill or fit_becomes_fill) {
                    minimap_height_is_editor_height = true;
                    const configured_minimap_scale = minimap_scale;
                    minimap_line_height = @min(line_height * pixel_ratio, @max(1, @floor(1 / contained.desired_ratio)));
                    if (is_viewport_wrapping and could_use_memory and remaining_width <= memory.stable_fit_remaining_width) {
                        // Same loop as above, for `fill` and viewport wrapping.
                        max_minimap_scale = memory.stable_fit_max_minimap_scale;
                    }
                    minimap_scale = @min(max_minimap_scale, @max(1, @floor(minimap_line_height / base_char_height)));
                    if (minimap_scale > configured_minimap_scale) {
                        minimap_width_multiplier = @min(2, minimap_scale / configured_minimap_scale);
                    }
                    minimap_char_width = minimap_scale / pixel_ratio / minimap_width_multiplier;
                    minimap_canvas_inner_height = @ceil(@max(contained.typical_viewport_line_count, contained.extra_lines_before_first_line + view_line_count + contained.extra_lines_beyond_last_line) * minimap_line_height);
                    if (is_viewport_wrapping) {
                        // Remember for next time.
                        memory.stable_minimap_layout_input = input;
                        memory.stable_fit_remaining_width = remaining_width;
                        memory.stable_fit_max_minimap_scale = minimap_scale;
                    } else {
                        memory.stable_minimap_layout_input = null;
                        memory.stable_fit_remaining_width = 0;
                    }
                }
            }
        }

        // Given:
        // (leaving 2px for the cursor to have space after the last character)
        // viewportColumn = (contentWidth - verticalScrollbarWidth - 2) / typicalHalfwidthCharacterWidth
        // minimapWidth = viewportColumn * minimapCharWidth
        // contentWidth = remainingWidth - minimapWidth
        const minimap_max_width = @floor(minimap_max_column * minimap_char_width);
        const minimap_width = @min(
            minimap_max_width,
            @max(0, @floor(((remaining_width - vertical_scrollbar_width - 2) * minimap_char_width) / (typical_halfwidth_character_width + minimap_char_width))) + MINIMAP_GUTTER_WIDTH,
        );

        var minimap_canvas_inner_width = @floor(pixel_ratio * minimap_width);
        const minimap_canvas_outer_width = minimap_canvas_inner_width / pixel_ratio;
        minimap_canvas_inner_width = @floor(minimap_canvas_inner_width * minimap_width_multiplier);

        const render_minimap: RenderMinimap = if (minimap_render_characters) .Text else .Blocks;
        const minimap_left: f64 = if (minimap_side == .left) 0 else (outer_width - minimap_width - vertical_scrollbar_width);

        return .{
            .render_minimap = render_minimap,
            .minimap_left = minimap_left,
            .minimap_width = minimap_width,
            .minimap_height_is_editor_height = minimap_height_is_editor_height,
            .minimap_is_sampling = minimap_is_sampling,
            .minimap_scale = minimap_scale,
            .minimap_line_height = minimap_line_height,
            .minimap_canvas_inner_width = minimap_canvas_inner_width,
            .minimap_canvas_inner_height = minimap_canvas_inner_height,
            .minimap_canvas_outer_width = minimap_canvas_outer_width,
            .minimap_canvas_outer_height = minimap_canvas_outer_height,
        };
    }

    /// Port of `EditorLayoutInfoComputer.computeLayout`.
    pub fn computeLayout(options: IComputedEditorOptions, env: EditorLayoutInfoComputerEnv) EditorLayoutInfo {
        const outer_width = toInt(env.outer_width);
        const outer_height = toInt(env.outer_height);
        const line_height = toInt(env.line_height);
        const line_numbers_digit_count = toInt(env.line_numbers_digit_count);
        const typical_halfwidth_character_width = env.typical_halfwidth_character_width;
        const max_digit_width = env.max_digit_width;
        const pixel_ratio = env.pixel_ratio;
        const view_line_count = env.view_line_count;

        const word_wrap_override2 = options.get(.wordWrapOverride2);
        const word_wrap_override1 = if (word_wrap_override2 == .inherit) options.get(.wordWrapOverride1) else word_wrap_override2;
        const word_wrap: WordWrap = switch (word_wrap_override1) {
            .inherit => options.get(.wordWrap),
            .off => .off,
            .on => .on,
        };

        const word_wrap_column: f64 = @floatFromInt(options.get(.wordWrapColumn));
        const word_wrap_indicator = options.get(.wordWrapIndicator);
        const is_dominated_by_long_lines = env.is_dominated_by_long_lines;

        const show_glyph_margin = options.get(.glyphMargin);
        const show_line_numbers = options.get(.lineNumbers).render_type != .Off;
        const line_numbers_min_chars: f64 = @floatFromInt(options.get(.lineNumbersMinChars));
        const scroll_beyond_last_line = options.get(.scrollBeyondLastLine);
        const padding = options.get(.padding);
        const minimap = options.get(.minimap);

        const scrollbar = options.get(.scrollbar);
        const vertical_scrollbar_width = scrollbar.vertical_scrollbar_size;
        const vertical_scrollbar_has_arrows = scrollbar.vertical_has_arrows;
        const scrollbar_arrow_size = scrollbar.arrow_size;
        const horizontal_scrollbar_height = scrollbar.horizontal_scrollbar_size;

        const folding = options.get(.folding);
        const show_folding_decoration = options.get(.showFoldingControls) != .never;

        var line_decorations_width = options.get(.lineDecorationsWidth);
        if (folding and show_folding_decoration) {
            line_decorations_width += 16;
        }

        var line_numbers_width: f64 = 0;
        if (show_line_numbers) {
            const digit_count = @max(line_numbers_digit_count, line_numbers_min_chars);
            line_numbers_width = @round(digit_count * max_digit_width);
        }

        var glyph_margin_width: f64 = 0;
        if (show_glyph_margin) {
            glyph_margin_width = line_height * env.glyph_margin_decoration_lane_count;
        }

        var glyph_margin_left: f64 = 0;
        var line_numbers_left = glyph_margin_left + glyph_margin_width;
        var decorations_left = line_numbers_left + line_numbers_width;
        var content_left = decorations_left + line_decorations_width;

        const remaining_width = outer_width - glyph_margin_width - line_numbers_width - line_decorations_width;

        var is_word_wrap_minified = false;
        var is_viewport_wrapping = false;
        var wrapping_column: f64 = -1;

        if (options.get(.accessibilitySupport) == .Enabled and word_wrap_override1 == .inherit and is_dominated_by_long_lines) {
            // Force viewport width wrapping if the model is dominated by long lines.
            is_word_wrap_minified = true;
            is_viewport_wrapping = true;
        } else if (word_wrap == .on or word_wrap == .bounded) {
            is_viewport_wrapping = true;
        } else if (word_wrap == .word_wrap_column) {
            wrapping_column = word_wrap_column;
        }

        var local_memory = ComputeOptionsMemory{};
        const memory: *ComputeOptionsMemory = env.memory orelse &local_memory;

        const minimap_layout = computeMinimapLayout(.{
            .outer_width = outer_width,
            .outer_height = outer_height,
            .line_height = line_height,
            .typical_halfwidth_character_width = typical_halfwidth_character_width,
            .pixel_ratio = pixel_ratio,
            .scroll_beyond_last_line = scroll_beyond_last_line,
            .padding_top = padding.top,
            .padding_bottom = padding.bottom,
            .minimap = minimap,
            .vertical_scrollbar_width = vertical_scrollbar_width,
            .view_line_count = view_line_count,
            .remaining_width = remaining_width,
            .is_viewport_wrapping = is_viewport_wrapping,
        }, memory);

        if (minimap_layout.render_minimap != .None and minimap_layout.minimap_left == 0) {
            // The minimap is rendered to the left, so move everything to the right.
            glyph_margin_left += minimap_layout.minimap_width;
            line_numbers_left += minimap_layout.minimap_width;
            decorations_left += minimap_layout.minimap_width;
            content_left += minimap_layout.minimap_width;
        }
        const content_width = remaining_width - minimap_layout.minimap_width;

        // (leaving 2px for the cursor to have space after the last character)
        const viewport_column = @max(1, @floor((content_width - vertical_scrollbar_width - 2) / typical_halfwidth_character_width));

        const vertical_arrow_size: f64 = if (vertical_scrollbar_has_arrows) scrollbar_arrow_size else 0;

        if (is_viewport_wrapping) {
            // Compute the actual wrapping column. Leave the rightmost column for
            // the word wrap indicator so that it does not overlap the wrapped
            // text or end up underneath the vertical scrollbar.
            wrapping_column = @max(1, viewport_column - (if (word_wrap_indicator) @as(f64, 1) else 0));
            if (word_wrap == .bounded) {
                wrapping_column = @min(wrapping_column, word_wrap_column);
            }
        }

        return .{
            .width = outer_width,
            .height = outer_height,
            .glyph_margin_left = glyph_margin_left,
            .glyph_margin_width = glyph_margin_width,
            .glyph_margin_decoration_lane_count = env.glyph_margin_decoration_lane_count,
            .line_numbers_left = line_numbers_left,
            .line_numbers_width = line_numbers_width,
            .decorations_left = decorations_left,
            .decorations_width = line_decorations_width,
            .content_left = content_left,
            .content_width = content_width,
            .minimap = minimap_layout,
            .viewport_column = viewport_column,
            .is_word_wrap_minified = is_word_wrap_minified,
            .is_viewport_wrapping = is_viewport_wrapping,
            .wrapping_column = wrapping_column,
            .vertical_scrollbar_width = vertical_scrollbar_width,
            .horizontal_scrollbar_height = horizontal_scrollbar_height,
            .overview_ruler = .{
                .top = vertical_arrow_size,
                .width = vertical_scrollbar_width,
                .height = outer_height - 2 * vertical_arrow_size,
                .right = 0,
            },
        };
    }
};

/// Port of `EditorWrappingInfoComputer`.
pub const EditorWrappingInfoComputer = struct {
    pub fn compute(options: IComputedEditorOptions, env: EditorLayoutInfoComputerEnv) EditorWrappingInfo {
        const layout_info = options.get(.layoutInfo);
        return .{
            .is_dominated_by_long_lines = env.is_dominated_by_long_lines,
            .is_word_wrap_minified = layout_info.is_word_wrap_minified,
            .is_viewport_wrapping = layout_info.is_viewport_wrapping,
            .wrapping_column = layout_info.wrapping_column,
        };
    }
};

//#endregion

test "editorOptions: configuration changed event" {
    const option_count = @typeInfo(EditorOption).@"enum".field_names.len;
    var values: [option_count]bool = @splat(false);
    values[@backingInt(EditorOption.lineNumbers)] = true;

    const event = ConfigurationChangedEvent.init(&values);
    try std.testing.expect(event.hasChanged(.lineNumbers));
    try std.testing.expect(!event.hasChanged(.fontSize));
}

test "editorOptions: option count" {
    try std.testing.expectEqual(@as(usize, 180), @typeInfo(EditorOption).@"enum".field_names.len);
}
