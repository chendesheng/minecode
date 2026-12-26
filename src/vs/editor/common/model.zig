// Port of the model contracts in `src/vs/editor/common/model.ts`.
const std = @import("std");
const Io = std.Io;
const Uri = std.Uri;
const Allocator = std.mem.Allocator;
const Range = @import("./core/range.zig").Range;
const TextChange = @import("./core/textChange.zig").TextChange;
const ArrayList = std.ArrayList;
const default_max_load_percentage = @import("std").hash_map.default_max_load_percentage;
const strings = @import("../../base/common/strings.zig");
const RegExp = @import("regexp").RegExp;
const WordCharacterClassifier = @import("./core/wordCharacterClassifier.zig").WordCharacterClassifier;
pub const ModelContentChange = @import("./textModelEvents.zig").ModelContentChange;
const ModelOptionsChangedEvent = @import("./textModelEvents.zig").ModelOptionsChangedEvent;
const String = @import("../../base/common/strings.zig").String;
const EOL = @import("./core/misc/eolCounter.zig").EOL;
const TokenMetadata = @import("./encodedTokenAttributes.zig").TokenMetadata;

pub const EndOfLinePreference = enum {
    TextDefined,
    LF,
    CRLF,
};

pub const SingleEditOperationIdentifier = struct {
    major: i64,
    minor: i64,
};

// A single edit operation, that has an identifier.
pub const IdentifiedSingleEditOperation = struct {
    // The range to replace. This can be empty to emulate a simple insert.
    range: Range,
    // The text to replace with. This can be null to emulate a simple delete.
    text: ?String,
    // This indicates that this operation has "insert" semantics.
    // i.e. forceMoveMarkers = true => if `range` is collapsed, all markers at the position will be moved.
    forceMoveMarkers: bool,

    // An identifier associated with this single edit operation.
    identifier: ?SingleEditOperationIdentifier,
    // This indicates that this operation is inserting automatic whitespace
    // that can be removed on next model edit operation if `config.trimAutoWhitespace` is true.
    // @internal
    isAutoWhitespaceEdit: ?bool,
    // This indicates that this operation is in a set of operations that are tracked and should not be "simplified".
    // @internal
    _isTracked: ?bool,

    pub fn init(range: Range, text: ?String) IdentifiedSingleEditOperation {
        return IdentifiedSingleEditOperation{
            .range = range,
            .text = text,
            .forceMoveMarkers = false,
            .identifier = null,
            .isAutoWhitespaceEdit = null,
            ._isTracked = null,
        };
    }
};

pub const ValidEditOperation = struct {
    // An identifier associated with this single edit operation.
    // @internal
    identifier: ?SingleEditOperationIdentifier,
    // The range to replace. This can be empty to emulate a simple insert.
    range: Range,
    // The text to replace with. This can be empty to emulate a simple delete.
    text: ?String,
    // @internal
    textChange: TextChange,

    // reverse edit operations
    sortIndex: ?i64,

    pub fn deinit(self: *ValidEditOperation) void {
        if (self.text) |*text| {
            text.deinit();
        }
        self.textChange.deinit();
    }
};

pub const ValidAnnotatedEditOperation = struct {
    identifier: ?SingleEditOperationIdentifier,
    range: Range,
    text: ?String,
    forceMoveMarkers: bool,
    isAutoWhitespaceEdit: bool,
    _isTracked: bool,

    pub fn fromRange(range: Range) ValidAnnotatedEditOperation {
        return ValidAnnotatedEditOperation{
            .identifier = null,
            .range = range,
            .text = null,
            .forceMoveMarkers = false,
            .isAutoWhitespaceEdit = false,
            ._isTracked = false,
        };
    }
    pub fn fromRangeAndText(range: Range, text: String) ValidAnnotatedEditOperation {
        return ValidAnnotatedEditOperation{
            .identifier = null,
            .range = range,
            .text = text,
            .forceMoveMarkers = false,
            .isAutoWhitespaceEdit = false,
            ._isTracked = false,
        };
    }
};

// @internal
pub const SearchData = struct {
    // The regex to search for. Always defined.
    regex: RegExp,
    // The word separator classifier.
    wordSeparators: ?*const WordCharacterClassifier,
    // The simple string to search for (if possible).
    simpleSearch: ?[]const u8,
    /// Pure-ASCII case-insensitive literal needle. Only valid to execute on
    /// buffers where `!mightContainNonBasicASCII()`; buffers containing
    /// non-ASCII bytes fall back to `regex` so Unicode case-folding stays exact.
    asciiCaseInsensitiveSearch: ?[]const u8 = null,
    /// JS `m` flag for the compiled regex (not an Oniguruma option: JS `m`
    /// makes `^`/`$` line anchors, while Oniguruma's SINGLELINE does the
    /// opposite).
    multiline: bool = false,

    pub fn init(regex: RegExp, wordSeparators: ?*const WordCharacterClassifier, simpleSearch: ?[]const u8, multiline: bool) SearchData {
        return SearchData{
            .regex = regex,
            .wordSeparators = wordSeparators,
            .simpleSearch = simpleSearch,
            .multiline = multiline,
        };
    }
};

pub const InternalModelContentChange = struct {
    modelContentChange: ModelContentChange,
    forceMoveMarkers: bool,
};

pub const ApplyEditsResult = struct {
    allocator: Allocator,
    reverseEdits: ?ArrayList(ValidEditOperation),
    changes: std.ArrayList(InternalModelContentChange),
    trimAutoWhitespaceLineNumbers: ?std.ArrayList(usize),

    pub fn deinit(self: *ApplyEditsResult) void {
        if (self.reverseEdits) |*edits| {
            for (edits.items) |*edit| {
                edit.deinit();
            }
            edits.deinit(self.allocator);
        }
        for (self.changes.items) |*change| change.modelContentChange.deinit();
        if (self.trimAutoWhitespaceLineNumbers) |*lines| {
            lines.deinit(self.allocator);
        }
        self.changes.deinit(self.allocator);
    }
};

pub const IndentSize = union(enum) {
    number: u8,
    tabSize: u1,
};

pub const TextModelCreationOptions = struct {
    tabSize: usize,
    indentSize: IndentSize,
    insertSpaces: bool,
    detectIndentation: bool,
    trimAutoWhitespace: bool,
    defaultEOL: EOL,
    isForSimpleWidget: bool,
    largeFileOptimizations: bool,
    bracketPairColorizationOptions: BracketPairColorizationOptions,
};

pub const BracketPairColorizationOptions = struct {
    enabled: bool,
    independentColorPoolPerBracketType: bool,

    pub fn equals(self: *const BracketPairColorizationOptions, other: BracketPairColorizationOptions) bool {
        return self.enabled == other.enabled and self.independentColorPoolPerBracketType == other.independentColorPoolPerBracketType;
    }
};

pub const TextModelUpdateOptions = struct {
    tabSize: ?usize,
    indentSize: ?IndentSize,
    insertSpaces: ?bool,
    trimAutoWhitespace: ?bool,
    bracketColorizationOptions: ?BracketPairColorizationOptions,
};

pub const TextModelResolvedOptions = struct {
    // _textModelResolvedOptionsBrand:
    tabSize: usize,
    indentSize: usize,
    _indentSizeIsTabSize: bool,
    insertSpaces: bool,
    defaultEOL: EOL,
    trimAutoWhitespace: bool,
    bracketPairColorizationOptions: BracketPairColorizationOptions,

    pub fn originalIndentSize(self: *const TextModelResolvedOptions) IndentSize {
        return if (self._indentSizeIsTabSize) .{ .tabSize = 1 } else .{ .number = self.indentSize };
    }

    // @internal
    pub fn init(
        tabSize: usize,
        indentSize: IndentSize,
        insertSpaces: bool,
        defaultEOL: EOL,
        trimAutoWhitespace: bool,
        bracketPairColorizationOptions: BracketPairColorizationOptions,
    ) TextModelResolvedOptions {
        var options = TextModelResolvedOptions{
            .tabSize = @max(1, tabSize),
            .indentSize = undefined,
            ._indentSizeIsTabSize = undefined,
            .insertSpaces = insertSpaces,
            .defaultEOL = defaultEOL,
            .trimAutoWhitespace = trimAutoWhitespace,
            .bracketPairColorizationOptions = bracketPairColorizationOptions,
        };

        switch (indentSize) {
            .tabSize => {
                options.indentSize = options.tabSize;
                options._indentSizeIsTabSize = true;
            },
            .number => |n| {
                options.indentSize = @max(1, n);
                options._indentSizeIsTabSize = false;
            },
        }

        return options;
    }

    // @internal
    pub fn equals(self: *const TextModelResolvedOptions, other: TextModelResolvedOptions) bool {
        return (self.tabSize == other.tabSize and self._indentSizeIsTabSize == other._indentSizeIsTabSize and self.indentSize == other.indentSize and self.insertSpaces == other.insertSpaces and self.defaultEOL == other.defaultEOL and self.trimAutoWhitespace == other.trimAutoWhitespace and self.bracketPairColorizationOptions.equals(other.bracketPairColorizationOptions));
    }

    // @internal
    pub fn createChangeEvent(self: *const TextModelResolvedOptions, newOpts: TextModelResolvedOptions) ModelOptionsChangedEvent {
        return ModelOptionsChangedEvent{
            .tabSize = self.tabSize != newOpts.tabSize,
            .indentSize = self.indentSize != newOpts.indentSize,
            .insertSpaces = self.insertSpaces != newOpts.insertSpaces,
            .trimAutoWhitespace = self.trimAutoWhitespace != newOpts.trimAutoWhitespace,
        };
    }
};

pub const FindMatch = struct {
    range: Range,
    matches: ?[]const []const u8,

    // @internal
    pub fn init(range: Range, matches: ?[]const []const u8) FindMatch {
        return FindMatch{
            .range = range,
            .matches = matches,
        };
    }

    pub fn freeList(list: *std.ArrayList(FindMatch), allocator: Allocator) void {
        for (list.items) |match| match.free(allocator);
        list.deinit(allocator);
    }

    pub fn free(self: *const FindMatch, allocator: Allocator) void {
        if (self.matches) |matches| {
            for (matches) |match| allocator.free(match);
            allocator.free(matches);
        }
    }
};

// Describes the behavior of decorations when typing/editing near their edges.
// Note: Please do not edit the values, as they very carefully match `DecorationRangeBehavior`
pub const TrackedRangeStickiness = enum(u2) {
    AlwaysGrowsWhenTypingAtEdges = 0,
    NeverGrowsWhenTypingAtEdges = 1,
    GrowsOnlyWhenTypingBefore = 2,
    GrowsOnlyWhenTypingAfter = 3,
};

pub fn uriToString(uri: Uri, allocator: Allocator) !std.ArrayList(u8) {
    var list: Io.Writer.Allocating = .init(allocator);
    errdefer list.deinit();
    const writer = &list.writer;

    try writer.print("{s}://", .{uri.scheme});

    if (uri.user) |user| {
        switch (user) {
            .raw => |_user| {
                try writer.writeAll(_user);
            },
            .percent_encoded => |_user| {
                try writer.writeAll(_user);
            },
        }
    }

    if (uri.password) |password| {
        switch (password) {
            .raw => |_password| {
                try writer.writeAll(":");
                try writer.writeAll(_password);
            },
            .percent_encoded => |_password| {
                try writer.writeAll(":");
                try writer.writeAll(_password);
            },
        }
    }

    if (uri.user != null or uri.password != null) {
        try writer.writeAll("@");
    }

    if (uri.host) |host| {
        switch (host) {
            .raw => |_host| {
                try writer.writeAll(_host);
            },
            .percent_encoded => |_host| {
                try writer.writeAll(_host);
            },
        }
    }

    if (uri.port) |port| {
        try writer.print(":{d}", .{port});
    }

    switch (uri.path) {
        .raw => |path| {
            try writer.writeAll(path);
        },
        .percent_encoded => |path| {
            try writer.writeAll(path);
        },
    }

    if (uri.query) |query| {
        switch (query) {
            .raw => |_query| {
                try writer.print("?{s}", .{_query});
            },
            .percent_encoded => |_query| {
                try writer.print("?{s}", .{_query});
            },
        }
    }

    if (uri.fragment) |fragment| {
        switch (fragment) {
            .raw => |_fragment| {
                try writer.print("#{s}", .{_fragment});
            },
            .percent_encoded => |_fragment| {
                try writer.print("#{s}", .{_fragment});
            },
        }
    }

    return std.ArrayList(u8).fromOwnedSlice(try list.toOwnedSlice());
}

test "uriToString" {
    const urls = [_][]const u8{
        "file:///Users/jason/Desktop/test.txt",
        "https://www.google.com",
        "https://www.google.com/search?q=zig",
        "ftp://user:password@ftp.mozilla.org/pub/firefox/releases/",
        "https://www.google.com/search?q=zig&oq=zig#fragment",
    };

    const allocator = std.testing.allocator;
    for (urls) |url| {
        const uri = try Uri.parse(url);
        var result = try uriToString(uri, allocator);
        defer result.deinit(allocator);
        try std.testing.expectEqualStrings(url, result.items);
    }
}

fn uriComponentEql(a: Uri.Component, b: Uri.Component) bool {
    switch (a) {
        .raw => |raw| {
            switch (b) {
                .raw => |b_raw| {
                    return std.mem.eql(u8, raw, b_raw);
                },
                .percent_encoded => return false,
            }
        },
        .percent_encoded => |raw| {
            switch (b) {
                .raw => return false,
                .percent_encoded => |b_raw| {
                    return std.mem.eql(u8, raw, b_raw);
                },
            }
        },
    }
}

fn uriComponentNullEql(a: ?Uri.Component, b: ?Uri.Component) bool {
    if (a == null and b == null) return true;
    if (a == null and b != null) return false;
    if (a != null and b == null) return false;
    return uriComponentEql(a.?, b.?);
}

pub fn uriEql(a: Uri, b: Uri) bool {
    if (!std.mem.eql(u8, a.scheme, b.scheme)) return false;
    if (!uriComponentNullEql(a.host, b.host)) return false;
    if (!uriComponentNullEql(a.user, b.user)) return false;
    if (!uriComponentNullEql(a.password, b.password)) return false;

    if (a.port == null and b.port != null) return false;
    if (a.port != null and b.port == null) return false;
    if (a.port != null and b.port != null and a.port.? != b.port.?) return false;

    if (!uriComponentEql(a.path, b.path)) return false;
    if (!uriComponentNullEql(a.query, b.query)) return false;
    if (!uriComponentNullEql(a.fragment, b.fragment)) return false;
    return true;
}

pub const UriContext = struct {
    fn hashComponent(writer: *Io.Writer, component: ?Uri.Component) void {
        if (component) |comp| {
            switch (comp) {
                .raw => |raw| {
                    writer.writeInt(u64, std.hash.Wyhash.hash(0, raw), .big) catch unreachable;
                },
                .percent_encoded => |raw| {
                    writer.writeInt(u64, std.hash.Wyhash.hash(0, raw), .big) catch unreachable;
                },
            }
        }
    }

    pub fn hash(self: @This(), s: Uri) u64 {
        _ = self;
        var buf: [64]u8 = @splat(0);
        var writer = Io.Writer.fixed(&buf);
        hashComponent(&writer, s.user);
        hashComponent(&writer, s.password);
        hashComponent(&writer, s.host);
        hashComponent(&writer, s.path);
        hashComponent(&writer, s.query);
        hashComponent(&writer, s.fragment);
        return std.hash.Wyhash.hash(0, &buf);
    }
    pub fn eql(self: @This(), a: Uri, b: Uri) bool {
        _ = self;
        return uriEql(a, b);
    }
};

pub fn UriHashMap(comptime V: type) type {
    return std.HashMap(Uri, V, UriContext, default_max_load_percentage);
}

test "UriHashMap" {
    var map = UriHashMap(i32).init(std.testing.allocator);
    defer map.deinit();

    const uri = try Uri.parse("https://google.com/search?q=zig#fragment");
    try map.put(uri, 1);
    try std.testing.expectEqual(map.get(uri), 1);

    const uri1 = try Uri.parse("https://google.com/search?q=zig#fragment");
    try std.testing.expectEqual(map.get(uri1), 1);

    const uri2 = try Uri.parse("https://google.com/search?q=rust#fragment");
    try map.put(uri2, 2);
    try std.testing.expectEqual(map.get(uri2), 2);
}

/// One syntactic token run of injected text. `length` is a byte length in
/// `InjectedTextOptions.content`.
pub const InjectedTextToken = struct {
    length: usize,
    metadata: TokenMetadata,
};

// Configures text that is injected into the view without changing the underlying document.
pub const InjectedTextOptions = struct {
    // Sets the text to inject. Must be a single line.
    content: []const u8,

    // @internal
    // Token runs covering `content`; null renders with the default token metadata.
    tokens: ?[]const InjectedTextToken = null,

    // If set, the decoration will be rendered inline with the text with this CSS class name.
    inlineClassName: ?[]const u8,

    // If there is an `inlineClassName` which affects letter spacing.
    inlineClassNameAffectsLetterSpacing: bool,

    // This field allows to attach data to this injected text.
    // The data can be read when injected texts at a given position are queried.
    attachedData: ?*anyopaque,

    // Configures cursor stops around injected text.
    // Defaults to {@link InjectedTextCursorStops.Both}.
    cursorStops: ?InjectedTextCursorStops,

    // Sets the width used to wrap this injected text in editor-font em units.
    // @internal
    widthInEm: ?f64 = null,
};

pub const InjectedTextCursorStops = enum {
    Both,
    Right,
    Left,
    None,
};

// Vertical Lane in the overview ruler of the editor.
pub const OverviewRulerLane = enum(u3) {
    Left = 1,
    Center = 2,
    Right = 4,
    Full = 7,
};

// Vertical Lane in the glyph margin of the editor.
pub const GlyphMarginLane = enum(u2) {
    Left = 1,
    Center = 2,
    Right = 3,
};

// The affinity of a position, used when converting between model and view positions.
pub const PositionAffinity = enum(u3) {
    // Prefers the left most position.
    Left = 0,
    // Prefers the right most position.
    Right = 1,
    // No preference.
    None = 2,
    // If the given position is on injected text, prefers the position left of it.
    LeftOfInjectedText = 3,
    // If the given position is on injected text, prefers the position right of it.
    RightOfInjectedText = 4,
};

// Position in the minimap to render the decoration.
pub const MinimapPosition = enum(u2) {
    Inline = 1,
    Gutter = 2,
};

// Section header style.
pub const MinimapSectionHeaderStyle = enum(u2) {
    Normal = 1,
    Underlined = 2,
};

// Options for rendering a model decoration in the overview ruler.
pub const ModelDecorationOverviewRulerOptions = struct {
    // The position in the overview ruler.
    position: OverviewRulerLane,
    // Terminal cell color for the overview marker. Upstream stores a CSS color
    // string; the TUI resolves colors to RGB cells.
    color: ?[3]u8 = null,
    // Theme color id resolved at the paint boundary when present.
    theme_id: ?[]const u8 = null,

    pub fn init(options: ModelDecorationOverviewRulerOptions) ModelDecorationOverviewRulerOptions {
        return options;
    }
};

// Options for rendering a model decoration in the minimap.
pub const ModelDecorationMinimapOptions = struct {
    // The position in the minimap.
    position: MinimapPosition,
    // If the decoration is for a section header, which header style.
    sectionHeaderStyle: ?MinimapSectionHeaderStyle,
    // If the decoration is for a section header, the header text.
    sectionHeaderText: ?[]u8,
};

pub const ModelDecorationGlyphMarginOptions = struct {
    // The position in the glyph margin.
    position: GlyphMarginLane,

    // Whether the glyph margin lane in {@link position} should be rendered even
    // outside of this decoration's range.
    persistLane: ?bool,
};

// Options for a model decoration.
pub const ModelDecorationOptions = struct {
    // Native sinks also use ownerId to group shared, model-wide decorations.
    // EditorDecorationsCollection uses it as the upstream editor identity.
    editor_scoped: bool = false,
    // Terminal adaptation of generated decoration-type CSS background rules.
    terminal_background: ?@import("../../base/common/color.zig").Color = null,
    // A debug description that can be used for inspecting model decorations.
    // @internal
    description: []const u8,
    // Customize the growing behavior of the decoration when typing at the edges of the decoration.
    // Defaults to TrackedRangeStickiness.AlwaysGrowsWhenTypingAtEdges
    stickiness: ?TrackedRangeStickiness,
    // CSS class name describing the decoration.
    className: ?[]const u8,
    // Indicates whether the decoration should span across the entire line when it continues onto the next line.
    shouldFillLineOnLineBreak: ?bool,
    blockClassName: ?[]const u8,
    // Indicates if this block should be rendered after the last line.
    // In this case, the range must be empty and set to the last line.
    blockIsAfterEnd: ?bool,
    blockDoesNotCollapse: ?bool,
    blockPadding: ?[4]usize,
    // Message to be rendered when hovering over the glyph margin decoration.
    glyphMarginHoverMessage: ?[]const []const u8,
    // Array of MarkdownString to render as the decoration message.
    hoverMessage: ?[]const u8,
    // Array of MarkdownString to render as the line number message.
    lineNumberHoverMessage: ?[]const []const u8,
    // Should the decoration expand to encompass a whole line.
    isWholeLine: ?bool,
    // Always render the decoration (even when the range it encompasses is collapsed).
    showIfCollapsed: ?bool,
    // Collapse the decoration if its entire range is being replaced via an edit.
    // @internal
    collapseOnReplaceEdit: ?bool,
    // Specifies the stack order of a decoration.
    // A decoration with greater stack order is always in front of a decoration with
    // a lower stack order when the decorations are on the same line.
    zIndex: ?usize,
    // If set, render this decoration in the overview ruler.
    overviewRuler: ?ModelDecorationOverviewRulerOptions,
    // If set, render this decoration in the minimap.
    minimap: ?ModelDecorationMinimapOptions,
    // If set, the decoration will be rendered in the glyph margin with this CSS class name.
    glyphMarginClassName: ?[]const u8,
    // If set and the decoration has {@link glyphMarginClassName} set, render this decoration
    // with the specified {@link IModelDecorationGlyphMarginOptions} in the glyph margin.
    glyphMargin: ?ModelDecorationGlyphMarginOptions,
    // If set, the decoration will override the line height of the lines it spans. Maximum value is 300px.
    lineHeight: ?usize,
    // Optionally override the font family of the decorated text.
    fontFamily: ?[]const u8,
    // Optionally override the font size of the decorated text.
    fontSize: ?[]const u8,
    // Optionally override the font weight of the decorated text.
    fontWeight: ?[]const u8,
    // Optionally override the font style of the decorated text.
    fontStyle: ?[]const u8,
    // If set, the decoration will be rendered in the lines decorations with this CSS class name.
    linesDecorationsClassName: ?[]const u8,
    // Controls the tooltip text of the line decoration.
    linesDecorationsTooltip: ?[]const u8,
    // If set, the decoration will be rendered on the line number.
    lineNumberClassName: ?[]const u8,
    // If set, the decoration will be rendered in the lines decorations with
    firstLineDecorationClassName: ?[]const u8,
    // If set, the decoration will be rendered in the margin (covering its full width) with this CSS class name.
    marginClassName: ?[]const u8,
    // If set, the decoration will be rendered inline with the text with this CSS class name.
    // Please use this only for CSS rules that must impact the text. For example, use `className`
    // to have a background color decoration.
    inlineClassName: ?[]const u8,
    // If there is an `inlineClassName` which affects letter spacing.
    inlineClassNameAffectsLetterSpacing: ?bool,
    // If set, the decoration will be rendered before the text with this CSS class name.
    beforeContentClassName: ?[]const u8,
    // If set, the decoration will be rendered after the text with this CSS class name.
    afterContentClassName: ?[]const u8,
    // If set, text will be injected in the view after the range.
    after: ?InjectedTextOptions,
    // If set, text will be injected in the view before the range.
    before: ?InjectedTextOptions,
    // Whether the decoration affects the font.
    // @internal
    affectsFont: ?bool,
    // If set, this decoration will not be rendered for comment tokens.
    // @internal
    hideInCommentTokens: ?bool,
    // If set, this decoration will not be rendered for string tokens.
    // @internal
    hideInStringTokens: ?bool,

    pub fn init(description: []const u8, stickiness: TrackedRangeStickiness) ModelDecorationOptions {
        return ModelDecorationOptions{
            .description = description,
            .blockClassName = null,
            .blockDoesNotCollapse = null,
            .blockIsAfterEnd = null,
            .blockPadding = null,
            .stickiness = stickiness,
            .zIndex = 0,
            .className = null,
            .shouldFillLineOnLineBreak = null,
            .hoverMessage = null,
            .glyphMarginHoverMessage = null,
            .lineNumberHoverMessage = null,
            .isWholeLine = null,
            .lineHeight = null,
            .fontFamily = null,
            .fontSize = null,
            .fontWeight = null,
            .fontStyle = null,
            .showIfCollapsed = null,
            .collapseOnReplaceEdit = null,
            .overviewRuler = null,
            .minimap = null,
            .glyphMargin = null,
            .glyphMarginClassName = null,
            .linesDecorationsClassName = null,
            .lineNumberClassName = null,
            .linesDecorationsTooltip = null,
            .firstLineDecorationClassName = null,
            .marginClassName = null,
            .inlineClassName = null,
            .inlineClassNameAffectsLetterSpacing = null,
            .beforeContentClassName = null,
            .afterContentClassName = null,
            .after = null,
            .before = null,
            .affectsFont = null,
            .hideInCommentTokens = null,
            .hideInStringTokens = null,
        };
    }
};

// A decoration in the model.
pub const ModelDecoration = struct {
    pub fn visibleTo(self: *const ModelDecoration, editor_id: usize) bool {
        return !self.options.editor_scoped or editor_id == 0 or self.ownerId == editor_id;
    }

    pub fn forEditor(items: []ModelDecoration, editor_id: usize) []const ModelDecoration {
        var length: usize = 0;
        for (items) |*item| {
            if (!item.visibleTo(editor_id)) continue;
            items[length] = item.*;
            length += 1;
        }
        return items[0..length];
    }

    // Identifier for a decoration.
    id: u64,
    // Identifier for a decoration's owner.
    ownerId: usize,
    // Range that this decoration covers.
    range: Range,
    // Options associated with this decoration.
    options: *ModelDecorationOptions,
};

// New model decorations.
pub const ModelDeltaDecoration = struct {
    // Range that this decoration covers.
    range: Range,
    // Options associated with this decoration.
    options: *ModelDecorationOptions,
};

const Position = @import("core/position.zig").Position;
const WordAtPosition = @import("../../base/common/utils.zig").WordAtPosition;
const LineTokens = @import("tokens/lineTokens.zig").LineTokens;

/// Borrowed language-provider model. The owning document must outlive every call.
pub const ITextModel = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        isTooLargeForSyncing: *const fn (*anyopaque) bool,
        isTooLargeForTokenization: *const fn (*anyopaque) bool,
        mightContainNonBasicASCII: *const fn (*anyopaque) bool,
        hasAccurateTokensForLine: *const fn (*anyopaque, lineNumber: usize) bool,
        getAllocator: *const fn (*anyopaque) Allocator,
        findMatches: *const fn (*anyopaque, searchString: []const u8, rawSearchScope: ?[]Range, isRegex: bool, matchCase: bool, wordSeparators: ?[]u8, captureMatches: bool, limitResultCount: usize) anyerror!std.ArrayList(FindMatch),
        findNextBracket: *const fn (*anyopaque, position: Position) ?BracketInfo,
        findPrevBracket: *const fn (*anyopaque, position: Position) ?BracketInfo,
        getLanguageConfigurationService: *const fn (*anyopaque) *LanguageConfigurationService,
        uri: *const fn (*anyopaque) Uri,
        clockIo: *const fn (*anyopaque) Io,
        getLanguageId: *const fn (*anyopaque) []const u8,
        getVersionId: *const fn (*anyopaque) u32,
        getAlternativeVersionId: *const fn (*anyopaque) u32,
        getLineCount: *const fn (*anyopaque) usize,
        getLineLength: *const fn (*anyopaque, lineNumber: usize) usize,
        getLineMaxColumn: *const fn (*anyopaque, lineNumber: usize) usize,
        getLineContent: *const fn (*anyopaque, lineNumber: usize) anyerror!String,
        getValue: *const fn (*anyopaque, eol: ?EndOfLinePreference, preserveBOM: bool) anyerror!String,
        getValueInRange: *const fn (*anyopaque, rawRange: Range, eol: ?EndOfLinePreference) anyerror!String,
        getWordAtPosition: *const fn (*anyopaque, position: Position) ?WordAtPosition,
        getWordUntilPosition: *const fn (*anyopaque, position: Position) WordAtPosition,
        validatePosition: *const fn (*anyopaque, position: Position) Position,
        validateRange: *const fn (*anyopaque, _range: Range) Range,
        getOffsetAt: *const fn (*anyopaque, rawPosition: Position) usize,
        getPositionAt: *const fn (*anyopaque, rawOffset: usize) Position,
        getFullModelRange: *const fn (*anyopaque) Range,
        getEOL: *const fn (*anyopaque) EOL,
        getOptions: *const fn (*anyopaque) TextModelResolvedOptions,
        forceTokenization: *const fn (*anyopaque, lineNumber: usize) void,
        isCheapToTokenize: *const fn (*anyopaque, lineNumber: usize) bool,
        getLanguageIdAtPosition: *const fn (*anyopaque, lineNumber: usize, column: usize) []const u8,
        getLineFirstNonWhitespaceColumn: *const fn (*anyopaque, lineNumber: usize) anyerror!usize,
        getLineLastNonWhitespaceColumn: *const fn (*anyopaque, lineNumber: usize) anyerror!usize,
        getValueLength: *const fn (*anyopaque, eol: ?EndOfLinePreference, preserveBOM: bool) usize,
        id: *const fn (*anyopaque) []const u8,
        isDisposed: *const fn (*anyopaque) bool,
        getLineTokens: *const fn (*anyopaque, line: usize) anyerror!LineTokens,
        encodedLanguageId: *const fn (*anyopaque) anyerror!u8,
    };

    pub fn isTooLargeForSyncing(self: ITextModel) bool {
        return self.vtable.isTooLargeForSyncing(self.context);
    }

    pub fn isTooLargeForTokenization(self: ITextModel) bool {
        return self.vtable.isTooLargeForTokenization(self.context);
    }

    pub fn mightContainNonBasicASCII(self: ITextModel) bool {
        return self.vtable.mightContainNonBasicASCII(self.context);
    }

    pub fn hasAccurateTokensForLine(self: ITextModel, lineNumber: usize) bool {
        return self.vtable.hasAccurateTokensForLine(self.context, lineNumber);
    }

    pub fn getAllocator(self: ITextModel) Allocator {
        return self.vtable.getAllocator(self.context);
    }

    pub fn findMatches(self: ITextModel, searchString: []const u8, rawSearchScope: ?[]Range, isRegex: bool, matchCase: bool, wordSeparators: ?[]u8, captureMatches: bool, limitResultCount: usize) anyerror!std.ArrayList(FindMatch) {
        return self.vtable.findMatches(self.context, searchString, rawSearchScope, isRegex, matchCase, wordSeparators, captureMatches, limitResultCount);
    }

    pub fn findNextBracket(self: ITextModel, position: Position) ?BracketInfo {
        return self.vtable.findNextBracket(self.context, position);
    }

    pub fn findPrevBracket(self: ITextModel, position: Position) ?BracketInfo {
        return self.vtable.findPrevBracket(self.context, position);
    }

    pub fn getLanguageConfigurationService(self: ITextModel) *LanguageConfigurationService {
        return self.vtable.getLanguageConfigurationService(self.context);
    }

    pub fn eql(self: ITextModel, other: ITextModel) bool {
        return self.context == other.context and self.vtable == other.vtable;
    }

    pub fn uri(self: ITextModel) Uri {
        return self.vtable.uri(self.context);
    }

    pub fn clockIo(self: ITextModel) Io {
        return self.vtable.clockIo(self.context);
    }

    pub fn getLanguageId(self: ITextModel) []const u8 {
        return self.vtable.getLanguageId(self.context);
    }

    pub fn getVersionId(self: ITextModel) u32 {
        return self.vtable.getVersionId(self.context);
    }

    pub fn getAlternativeVersionId(self: ITextModel) u32 {
        return self.vtable.getAlternativeVersionId(self.context);
    }

    pub fn getLineCount(self: ITextModel) usize {
        return self.vtable.getLineCount(self.context);
    }

    pub fn getLineLength(self: ITextModel, lineNumber: usize) usize {
        return self.vtable.getLineLength(self.context, lineNumber);
    }

    pub fn getLineMaxColumn(self: ITextModel, lineNumber: usize) usize {
        return self.vtable.getLineMaxColumn(self.context, lineNumber);
    }

    pub fn getLineContent(self: ITextModel, lineNumber: usize) anyerror!String {
        return self.vtable.getLineContent(self.context, lineNumber);
    }

    pub fn getValue(self: ITextModel, eol: ?EndOfLinePreference, preserveBOM: bool) anyerror!String {
        return self.vtable.getValue(self.context, eol, preserveBOM);
    }

    pub fn getValueInRange(self: ITextModel, rawRange: Range, eol: ?EndOfLinePreference) anyerror!String {
        return self.vtable.getValueInRange(self.context, rawRange, eol);
    }

    pub fn getWordAtPosition(self: ITextModel, position: Position) ?WordAtPosition {
        return self.vtable.getWordAtPosition(self.context, position);
    }

    pub fn getWordUntilPosition(self: ITextModel, position: Position) WordAtPosition {
        return self.vtable.getWordUntilPosition(self.context, position);
    }

    pub fn validatePosition(self: ITextModel, position: Position) Position {
        return self.vtable.validatePosition(self.context, position);
    }

    pub fn validateRange(self: ITextModel, _range: Range) Range {
        return self.vtable.validateRange(self.context, _range);
    }

    pub fn getOffsetAt(self: ITextModel, rawPosition: Position) usize {
        return self.vtable.getOffsetAt(self.context, rawPosition);
    }

    pub fn getPositionAt(self: ITextModel, rawOffset: usize) Position {
        return self.vtable.getPositionAt(self.context, rawOffset);
    }

    pub fn getFullModelRange(self: ITextModel) Range {
        return self.vtable.getFullModelRange(self.context);
    }

    pub fn getEOL(self: ITextModel) EOL {
        return self.vtable.getEOL(self.context);
    }

    pub fn getOptions(self: ITextModel) TextModelResolvedOptions {
        return self.vtable.getOptions(self.context);
    }

    pub fn forceTokenization(self: ITextModel, lineNumber: usize) void {
        return self.vtable.forceTokenization(self.context, lineNumber);
    }

    pub fn isCheapToTokenize(self: ITextModel, lineNumber: usize) bool {
        return self.vtable.isCheapToTokenize(self.context, lineNumber);
    }

    pub fn getLanguageIdAtPosition(self: ITextModel, lineNumber: usize, column: usize) []const u8 {
        return self.vtable.getLanguageIdAtPosition(self.context, lineNumber, column);
    }

    pub fn getLineFirstNonWhitespaceColumn(self: ITextModel, lineNumber: usize) anyerror!usize {
        return self.vtable.getLineFirstNonWhitespaceColumn(self.context, lineNumber);
    }

    pub fn getLineLastNonWhitespaceColumn(self: ITextModel, lineNumber: usize) anyerror!usize {
        return self.vtable.getLineLastNonWhitespaceColumn(self.context, lineNumber);
    }

    pub fn getValueLength(self: ITextModel, eol: ?EndOfLinePreference, preserveBOM: bool) usize {
        return self.vtable.getValueLength(self.context, eol, preserveBOM);
    }

    pub fn id(self: ITextModel) []const u8 {
        return self.vtable.id(self.context);
    }

    pub fn isDisposed(self: ITextModel) bool {
        return self.vtable.isDisposed(self.context);
    }

    pub fn getLineTokens(self: ITextModel, line: usize) anyerror!LineTokens {
        return self.vtable.getLineTokens(self.context, line);
    }

    pub fn encodedLanguageId(self: ITextModel) anyerror!u8 {
        return self.vtable.encodedLanguageId(self.context);
    }

    pub fn getLineContentAlloc(self: ITextModel, allocator: Allocator, line: usize) ![]u8 {
        var value = try self.getLineContent(line);
        defer value.deinit();
        return allocator.dupe(u8, value.items);
    }
};

/// A single bracket, used by bracket-pair colorization.
pub const BracketInfo = struct {
    range: Range,
    /// 0-based bracket-pair nesting level, or -1 for an unexpected closer.
    nestingLevel: isize,
    nestingLevelOfEqualBracketType: usize,
    isInvalid: bool,
    isColorized: bool,
    bracketText: []const u8,
    languageId: []const u8,
    _startOffset: usize,
    _endOffset: usize,
};

const LanguageConfigurationService = @import("languages/languageConfigurationRegistry.zig").LanguageConfigurationService;
