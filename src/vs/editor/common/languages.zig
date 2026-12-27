// Port of `src/vs/editor/common/languages.ts`.
// Terminal adaptation: namespace symbols keep their Codicon ID for theming
// and use Nerd Font md-code_braces for more even strokes in a single cell.

const std = @import("std");
const IDisposable = @import("../../base/common/lifecycle.zig").IDisposable;
const codicons = @import("../../base/common/codicons.zig");
const icon_presentation = @import("../../platform/theme/common/iconPresentation.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Position = @import("./core/position.zig").Position;
const ContiguousMultilineTokens = @import("./tokens/contiguousMultilineTokens.zig").ContiguousMultilineTokens;
const ITextModel = @import("model.zig").ITextModel;
const TokenPacked = @import("./tokens/lineTokens.zig").TokenPacked;
const LanguageId = @import("./encodedTokenAttributes.zig").LanguageId;
const Range = @import("./core/range.zig").Range;
const ModelContentChangedEvent = @import("./textModelEvents.zig").ModelContentChangedEvent;
const CancellationToken = @import("../../base/common/cancellation.zig").CancellationToken;
const data_transfer = @import("../../base/common/dataTransfer.zig");
const HierarchicalKind = @import("../../base/common/hierarchicalKind.zig").HierarchicalKind;

pub const NULL_LANGUAGE_ID = "nullLanguage";

// @internal
pub const LanguageIdCodec = struct {
    _languageIdToLanguage: std.ArrayList([]const u8),
    _languageToLanguageId: std.StringHashMap(u8),

    pub fn init(allocator: Allocator) !LanguageIdCodec {
        var codec = LanguageIdCodec{
            ._languageIdToLanguage = .empty,
            ._languageToLanguageId = std.StringHashMap(u8).init(allocator),
        };
        errdefer codec.deinit();
        try codec._register(NULL_LANGUAGE_ID, @backingInt(LanguageId.Null));
        try codec._register("plaintext", @backingInt(LanguageId.PlainText));
        return codec;
    }

    pub fn deinit(self: *LanguageIdCodec) void {
        self._languageIdToLanguage.deinit(self._languageToLanguageId.allocator);
        self._languageToLanguageId.deinit();
    }

    fn _register(self: *LanguageIdCodec, language: []const u8, languageId: u8) !void {
        try self._languageIdToLanguage.append(self._languageToLanguageId.allocator, language);
        errdefer _ = self._languageIdToLanguage.pop();
        try self._languageToLanguageId.put(language, languageId);
    }

    pub fn register(self: *LanguageIdCodec, language: []const u8) !void {
        if (self._languageToLanguageId.get(language)) |_| {
            return;
        }
        if (self._languageIdToLanguage.items.len > std.math.maxInt(u8)) return error.TooManyLanguages;
        const languageId: u8 = @intCast(self._languageIdToLanguage.items.len);
        try self._register(language, languageId);
    }

    pub fn encodeLanguageId(self: *const LanguageIdCodec, language: []const u8) !u8 {
        if (self._languageToLanguageId.get(language)) |languageId| {
            return languageId;
        }
        return @backingInt(LanguageId.Null);
    }

    pub fn decodeLanguageId(self: *LanguageIdCodec, languageId: u8) []const u8 {
        if (languageId < self._languageIdToLanguage.items.len) {
            return self._languageIdToLanguage.items[languageId];
        }
        return NULL_LANGUAGE_ID;
    }

    /// Erases the concrete codec behind `ILanguageIdCodec`.
    pub fn interface(self: *LanguageIdCodec) ILanguageIdCodec {
        return .{
            .context = self,
            .encodeLanguageId = struct {
                fn call(context: *anyopaque, languageId: []const u8) !u8 {
                    const codec: *LanguageIdCodec = @ptrCast(@alignCast(context));
                    return codec.encodeLanguageId(languageId);
                }
            }.call,
            .decodeLanguageId = struct {
                fn call(context: *anyopaque, languageId: u8) []const u8 {
                    const codec: *LanguageIdCodec = @ptrCast(@alignCast(context));
                    return codec.decodeLanguageId(languageId);
                }
            }.call,
        };
    }
};

/// A codec which can encode and decode a string `languageId` as a number.
pub const ILanguageIdCodec = struct {
    context: *anyopaque,
    encodeLanguageId: *const fn (context: *anyopaque, languageId: []const u8) anyerror!u8,
    decodeLanguageId: *const fn (context: *anyopaque, languageId: u8) []const u8,

    pub fn encode(self: ILanguageIdCodec, language_id: []const u8) !u8 {
        return self.encodeLanguageId(self.context, language_id);
    }

    pub fn decode(self: ILanguageIdCodec, language_id: u8) []const u8 {
        return self.decodeLanguageId(self.context, language_id);
    }
};

test "ILanguageIdCodec: adapts the concrete codec" {
    var codec = try LanguageIdCodec.init(std.testing.allocator);
    defer codec.deinit();
    try codec.register("zig");

    const codec_iface = codec.interface();
    const zig_id = try codec_iface.encode("zig");
    try std.testing.expectEqualStrings("zig", codec_iface.decode(zig_id));
    try std.testing.expectEqualStrings(NULL_LANGUAGE_ID, codec_iface.decode(@backingInt(LanguageId.Null)));
}

pub const Token = struct {
    offset: usize,
    type_: []const u8,
    language: []const u8,

    pub fn init(
        offset: usize,
        type_: []const u8,
        language: []const u8,
    ) Token {
        return Token{
            .offset = offset,
            .type_ = type_,
            .language = language,
        };
    }

    pub fn toString(self: *Token, writer: *Io.Writer) !void {
        try writer.print("({d}, {s})", .{ self.offset, self.type_ });
    }
};

// @internal
pub const TokenizationSupportChangedEvent = struct {
    changedLanguages: []const []const u8,
    changedColorMap: bool,

    pub fn affects(self: *const TokenizationSupportChangedEvent, languageId: []const u8) bool {
        for (self.changedLanguages) |changedLanguage| {
            if (std.mem.eql(u8, changedLanguage, languageId)) {
                return true;
            }
        }
        return false;
    }
};

// @internal
pub const TokenizationResult = struct {
    tokens: []Token,
    endState: IState,

    pub fn init(tokens: []Token, endState: IState) TokenizationResult {
        return TokenizationResult{
            .tokens = tokens,
            .endState = endState,
        };
    }
};

// @internal
pub const EncodedTokenizationResult = struct {
    tokens: []TokenPacked,
    endState: IState,

    pub fn init(tokens: []TokenPacked, endState: IState) EncodedTokenizationResult {
        return EncodedTokenizationResult{
            .tokens = tokens,
            .endState = endState,
        };
    }
};

pub const SyntaxNode = struct {
    startIndex: usize,
    endIndex: usize,
    startPosition: Position,
    endPosition: Position,
};

pub const QueryCapture = struct {
    name: []u8,
    text: ?[]u8,
    node: SyntaxNode,
    encodedLanguageId: u32,
};

// The state of a tokenizer between two lines.
//
// States are interface objects: `context` points at the concrete state data and
// `vtable` provides the operations. Clones must be allocated with the supplied
// allocator.
pub const IState = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        clone: *const fn (context: *anyopaque, allocator: Allocator) anyerror!IState,
        equals: *const fn (context: *anyopaque, other: IState) bool,
    };

    pub fn clone(self: IState, allocator: Allocator) anyerror!IState {
        return self.vtable.clone(self.context, allocator);
    }

    pub fn equals(self: IState, other: IState) bool {
        return self.vtable.equals(self.context, other);
    }
};

// @internal
pub const ITokenizationSupport = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        // If true, the background tokenizer will only be used to verify tokens
        // against the default background tokenizer. Used for debugging.
        backgroundTokenizerShouldOnlyVerifyTokens: ?bool = null,
        getInitialState: *const fn (context: *anyopaque, allocator: Allocator) anyerror!IState,
        tokenize: ?*const fn (context: *anyopaque, allocator: Allocator, line: []const u8, hasEOL: bool, state: IState) anyerror!TokenizationResult = null,
        tokenizeEncoded: *const fn (context: *anyopaque, io: std.Io, allocator: Allocator, line: []const u8, hasEOL: bool, state: IState) anyerror!EncodedTokenizationResult,
        /// Native lifetime adaptation: a stateful tokenizer may allocate
        /// retained state in the model's arena instead of its shared grammar.
        tokenizeEncodedWithStateAllocator: ?*const fn (context: *anyopaque, io: std.Io, scratch: Allocator, state_allocator: Allocator, line: []const u8, hasEOL: bool, state: IState) anyerror!EncodedTokenizationResult = null,
        /// Incremental live-editing adaptation: supplies the line's previous
        /// end state so unchanged end states can be reused with zero
        /// allocations in `state_allocator`.
        tokenizeEncodedIncremental: ?*const fn (context: *anyopaque, io: std.Io, scratch: Allocator, state_allocator: Allocator, line: []const u8, hasEOL: bool, state: IState, prev_end_state: ?IState) anyerror!EncodedTokenizationResult = null,
        // Can be null if default background tokenization should be used.
        createBackgroundTokenizer: ?*const fn (context: *anyopaque, textModel: ITextModel, store: IBackgroundTokenizationStore) IBackgroundTokenizer = null,
        dispose: ?*const fn (context: *anyopaque) void = null,
    };

    pub fn getInitialState(self: ITokenizationSupport, allocator: Allocator) anyerror!IState {
        return self.vtable.getInitialState(self.context, allocator);
    }

    pub fn tokenizeEncoded(self: ITokenizationSupport, io: std.Io, allocator: Allocator, line: []const u8, hasEOL: bool, state: IState) anyerror!EncodedTokenizationResult {
        return self.vtable.tokenizeEncoded(self.context, io, allocator, line, hasEOL, state);
    }

    pub fn tokenizeEncodedWithStateAllocator(self: ITokenizationSupport, io: std.Io, scratch: Allocator, state_allocator: Allocator, line: []const u8, hasEOL: bool, state: IState) anyerror!EncodedTokenizationResult {
        if (self.vtable.tokenizeEncodedWithStateAllocator) |tokenize_fn| return tokenize_fn(self.context, io, scratch, state_allocator, line, hasEOL, state);
        return self.tokenizeEncoded(io, scratch, line, hasEOL, state);
    }

    pub fn tokenizeEncodedIncremental(self: ITokenizationSupport, io: std.Io, scratch: Allocator, state_allocator: Allocator, line: []const u8, hasEOL: bool, state: IState, prev_end_state: ?IState) anyerror!EncodedTokenizationResult {
        if (self.vtable.tokenizeEncodedIncremental) |tokenize_fn| return tokenize_fn(self.context, io, scratch, state_allocator, line, hasEOL, state, prev_end_state);
        return self.tokenizeEncodedWithStateAllocator(io, scratch, state_allocator, line, hasEOL, state);
    }

    pub fn createBackgroundTokenizer(self: ITokenizationSupport, textModel: ITextModel, store: IBackgroundTokenizationStore) ?IBackgroundTokenizer {
        const create = self.vtable.createBackgroundTokenizer orelse return null;
        return create(self.context, textModel, store);
    }

    pub fn dispose(self: ITokenizationSupport) void {
        if (self.vtable.dispose) |disposeFn| disposeFn(self.context);
    }
};

// @internal
pub const IBackgroundTokenizer = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        // Instructs the background tokenizer to set the tokens for the given
        // range again. This might be necessary if the renderer overwrote those
        // tokens with heuristically computed ones for some viewport, when the
        // change does not even propagate to that viewport.
        requestTokens: *const fn (context: *anyopaque, startLineNumber: usize, endLineNumberExclusive: usize) void,
        reportMismatchingTokens: ?*const fn (context: *anyopaque, lineNumber: usize) void = null,
        dispose: ?*const fn (context: *anyopaque) void = null,
        // Terminal adaptations of upstream's web-worker callbacks. The editor
        // main loop drives `poll` and drains the worker responses; upstream
        // delivers them through the browser message queue instead.
        poll: ?*const fn (context: *anyopaque) bool = null,
        isPending: ?*const fn (context: *anyopaque) bool = null,
        onDidChangeContent: ?*const fn (context: *anyopaque, e: *const ModelContentChangedEvent) void = null,
    };

    pub fn requestTokens(self: IBackgroundTokenizer, startLineNumber: usize, endLineNumberExclusive: usize) void {
        self.vtable.requestTokens(self.context, startLineNumber, endLineNumberExclusive);
    }

    pub fn reportMismatchingTokens(self: IBackgroundTokenizer, lineNumber: usize) void {
        if (self.vtable.reportMismatchingTokens) |report| report(self.context, lineNumber);
    }

    pub fn dispose(self: IBackgroundTokenizer) void {
        if (self.vtable.dispose) |disposeFn| disposeFn(self.context);
    }

    pub fn poll(self: IBackgroundTokenizer) bool {
        const pollFn = self.vtable.poll orelse return false;
        return pollFn(self.context);
    }

    pub fn isPending(self: IBackgroundTokenizer) bool {
        const pendingFn = self.vtable.isPending orelse return false;
        return pendingFn(self.context);
    }

    pub fn onDidChangeContent(self: IBackgroundTokenizer, e: *const ModelContentChangedEvent) void {
        if (self.vtable.onDidChangeContent) |notify| notify(self.context, e);
    }
};

/// Creates a background tokenizer for a model. Upstream installs this factory
/// in the workbench TextMate feature; the terminal registry owns the process
/// worker instead, so the editor backend can ask for it without importing the
/// workbench.
// @internal
pub const IBackgroundTokenizerFactory = struct {
    context: *anyopaque,
    create: *const fn (context: *anyopaque, textModel: ITextModel, store: IBackgroundTokenizationStore) ?IBackgroundTokenizer,
};

// @internal
pub const IBackgroundTokenizationStore = struct {
    context: *anyopaque,
    setTokens: *const fn (context: *anyopaque, tokens: []ContiguousMultilineTokens) void,

    setEndState: *const fn (context: *anyopaque, lineNumber: usize, state: IState) void,

    // Should be called to indicate that the background tokenization has finished for now.
    backgroundTokenizationFinished: *const fn (context: *anyopaque) void,
};

// @internal
pub const LazyTokenizationSupport = struct {
    context: *anyopaque,
    createSupport: *const fn (context: *anyopaque) ?ITokenizationSupport,
    _tokenizationSupport: ?ITokenizationSupport = null,

    pub fn init(context: *anyopaque, createSupport: *const fn (context: *anyopaque) ?ITokenizationSupport) LazyTokenizationSupport {
        return LazyTokenizationSupport{
            .context = context,
            .createSupport = createSupport,
            ._tokenizationSupport = null,
        };
    }

    pub fn getTokenizationSupport(self: *LazyTokenizationSupport) ?ITokenizationSupport {
        if (self._tokenizationSupport) |tokenizationSupport| {
            return tokenizationSupport;
        }
        self._tokenizationSupport = self.createSupport(self.context);
        return self._tokenizationSupport;
    }
};

/// A color in the document, with components normalized to [0, 1].
pub const IColor = struct {
    red: f32,
    green: f32,
    blue: f32,
    alpha: f32,
};

/// A color and the range of the document it was found at.
pub const IColorInformation = struct {
    range: @import("./core/range.zig").Range,
    color: IColor,
};

/// A markdown string used by hover contents.
pub const IMarkdownString = struct {
    value: []const u8,
    is_trusted: ?bool = null,
    support_theme_icons: ?bool = null,
    support_html: ?bool = null,
};

pub const MarkdownString = struct {
    value: []const u8,
    is_trusted: ?bool = null,
    support_theme_icons: ?bool = null,
    support_html: ?bool = null,

    pub fn init(value: []const u8) MarkdownString {
        return .{ .value = value };
    }

    pub fn interface(self: *const MarkdownString) IMarkdownString {
        return .{
            .value = self.value,
            .is_trusted = self.is_trusted,
            .support_theme_icons = self.support_theme_icons,
            .support_html = self.support_html,
        };
    }
};

pub const HoverVerbosityAction = enum(u32) {
    Increase = 0,
    Decrease = 1,
};

/// Additional information for a symbol or word, rendered in a tooltip-like
/// widget by the editor.
pub const Hover = struct {
    /// Extension-host `HoverWithId`; retained in the provider's upstream
    /// bounded ten-result cache for a subsequent verbosity request.
    id: ?u32 = null,
    contents: []const IMarkdownString,
    range: ?Range = null,
    can_increase_verbosity: ?bool = null,
    can_decrease_verbosity: ?bool = null,
};

pub const HoverVerbosityRequest = struct {
    verbosity_delta: i32,
    previous_hover: Hover,
};

pub const HoverContext = struct {
    verbosity_request: ?HoverVerbosityRequest = null,
};

pub const HoverCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?Hover) void,
};

/// The contract between extensions and the hover feature.
pub const HoverProvider = struct {
    context: *anyopaque,
    request_hover: ?*const fn (*anyopaque, Allocator, ITextModel, Position, CancellationToken, ?*const HoverContext, HoverCallback) anyerror!?@import("../../base/common/lifecycle.zig").IDisposable = null,
    provide_hover: *const fn (
        context: *anyopaque,
        model: ITextModel,
        position: Position,
        token: CancellationToken,
        hover_context: ?*const HoverContext,
    ) anyerror!?Hover,
};

/// Port of `DocumentHighlightKind` from
/// `src/vs/editor/common/languages.ts`.
pub const DocumentHighlightKind = enum(u8) {
    /// A textual occurrence.
    Text = 0,
    /// Read-access of a symbol, like reading a variable.
    Read = 1,
    /// Write-access of a symbol, like writing to a variable.
    Write = 2,
};

/// Port of `DocumentHighlight`. The kind defaults to `Text` when omitted.
pub const DocumentHighlight = struct {
    range: Range,
    kind: ?DocumentHighlightKind = null,
};

/// Port of `DocumentHighlightProvider`. The result lives in the request
/// allocator; callbacks adapt providers which return a Promise upstream.
pub const DocumentHighlightProvider = struct {
    context: *anyopaque,
    textual_fallback: bool = false,
    request_document_highlights: ?*const fn (*anyopaque, Allocator, ITextModel, Position, CancellationToken, DocumentHighlightCallback) anyerror!?@import("../../base/common/lifecycle.zig").IDisposable = null,
    provide_document_highlights: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        token: CancellationToken,
    ) anyerror!?[]const DocumentHighlight,
};

pub const DocumentHighlightCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?[]const DocumentHighlight) void,
};

/// ResourceMap<DocumentHighlight[]> projection returned by upstream's
/// `MultiDocumentHighlightProvider`.
pub const MultiDocumentHighlight = struct {
    uri: std.Uri,
    highlights: []const DocumentHighlight,
};

pub const MultiDocumentHighlightCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?[]const MultiDocumentHighlight) void,
};

pub const MultiDocumentHighlightProvider = struct {
    context: *anyopaque,
    request_multi_document_highlights: ?*const fn (*anyopaque, Allocator, ITextModel, Position, []const ITextModel, CancellationToken, MultiDocumentHighlightCallback) anyerror!?@import("../../base/common/lifecycle.zig").IDisposable = null,
    provide_multi_document_highlights: *const fn (*anyopaque, Allocator, ITextModel, Position, []const ITextModel, CancellationToken) anyerror!?[]const MultiDocumentHighlight,
};

pub const InlayHintKind = enum(u8) { Type = 1, Parameter = 2 };
pub const InlayHintLabelPart = struct {
    label: []const u8,
    tooltip: ?[]const u8 = null,
    // A cross-resource location retains its one-based UTF-16 range until opened.
    location: ?Location = null,
    command: ?Command = null,
};
pub const InlayHint = struct {
    position: Position,
    label: []const InlayHintLabelPart,
    kind: ?InlayHintKind = null,
    tooltip: ?[]const u8 = null,
    padding_left: bool = false,
    padding_right: bool = false,
    text_edits: []const TextEdit = &.{},
    cache_id: ?[2]u32 = null,
};
pub const InlayHintList = struct {
    hints: []const InlayHint = &.{},
    release: @import("../../base/common/lifecycle.zig").IDisposable = .none,
    pub fn dispose(self: *InlayHintList) void {
        self.release.dispose();
        self.release = .none;
    }
};
pub const InlayHintsCallback = struct { context: *anyopaque, complete: *const fn (*anyopaque, anyerror!?InlayHintList) void };
pub const ResolveInlayHintCallback = struct { context: *anyopaque, complete: *const fn (*anyopaque, anyerror!?InlayHint) void };
pub const InlayHintsProvider = struct {
    context: *anyopaque,
    display_name: []const u8 = "",
    on_did_change: ?*@import("../../base/common/event.zig").Emitter(void) = null,
    request_inlay_hints: *const fn (*anyopaque, Allocator, ITextModel, Range, InlayHintsCallback) anyerror!@import("../../base/common/lifecycle.zig").IDisposable,
    resolve_inlay_hint: ?*const fn (*anyopaque, Allocator, ITextModel, InlayHint, ResolveInlayHintCallback) anyerror!@import("../../base/common/lifecycle.zig").IDisposable = null,
};

pub const SemanticTokensLegend = struct {
    token_types: []const []const u8,
    token_modifiers: []const []const u8,
};
pub const SemanticTokensResult = @import("services/semanticTokensDto.zig").DecodedSemanticTokensDto;
pub const SemanticTokensCallback = struct { context: *anyopaque, complete: *const fn (*anyopaque, anyerror!?SemanticTokensResult) void };
pub const DocumentSemanticTokensProvider = struct {
    context: *anyopaque,
    legend: SemanticTokensLegend,
    on_did_change: ?*@import("../../base/common/event.zig").Emitter(void) = null,
    request_document_semantic_tokens: *const fn (*anyopaque, Allocator, ITextModel, ?u32, SemanticTokensCallback) anyerror!@import("../../base/common/lifecycle.zig").IDisposable,
    release_document_semantic_tokens: *const fn (*anyopaque, u32) void,
};
pub const DocumentRangeSemanticTokensProvider = struct {
    context: *anyopaque,
    legend: SemanticTokensLegend,
    on_did_change: ?*@import("../../base/common/event.zig").Emitter(void) = null,
    request_document_range_semantic_tokens: *const fn (*anyopaque, Allocator, ITextModel, Range, SemanticTokensCallback) anyerror!@import("../../base/common/lifecycle.zig").IDisposable,
};

pub const SignatureHelpTriggerKind = enum(u8) { Invoke = 1, TriggerCharacter = 2, ContentChange = 3 };
pub const ParameterInformation = struct {
    // Offset labels are UTF-8 byte offsets after wire decoding.
    label: union(enum) { text: []const u8, offsets: [2]usize },
    documentation: ?[]const u8 = null,
};
pub const SignatureInformation = struct {
    label: []const u8,
    documentation: ?[]const u8 = null,
    parameters: []const ParameterInformation = &.{},
    active_parameter: ?usize = null,
};
pub const SignatureHelp = struct {
    signatures: []const SignatureInformation,
    active_signature: usize = 0,
    active_parameter: usize = 0,
    // The extension-host DTO preserves its cache id and original Markdown
    // metadata when it is passed back as activeSignatureHelp.
    dto: ?std.json.Value = null,
};
pub const SignatureHelpContext = struct {
    trigger_kind: SignatureHelpTriggerKind,
    trigger_character: ?[]const u8 = null,
    is_retrigger: bool = false,
    active_signature_help: ?SignatureHelp = null,
};
pub const SignatureHelpResult = struct {
    value: SignatureHelp,
    release: @import("../../base/common/lifecycle.zig").IDisposable = .none,
    pub fn dispose(self: *SignatureHelpResult) void {
        self.release.dispose();
        self.release = .none;
    }
};
pub const SignatureHelpCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?SignatureHelpResult) void,
};
pub const SignatureHelpProvider = struct {
    context: *anyopaque,
    trigger_characters: []const []const u8 = &.{},
    retrigger_characters: []const []const u8 = &.{},
    provide_signature_help: *const fn (*anyopaque, Allocator, ITextModel, Position, SignatureHelpContext, CancellationToken) anyerror!?SignatureHelpResult,
    request_signature_help: ?*const fn (*anyopaque, Allocator, ITextModel, Position, SignatureHelpContext, SignatureHelpCallback) anyerror!@import("../../base/common/lifecycle.zig").IDisposable = null,
};

/// Upstream FoldingRange uses one-based line numbers and an optional kind.
pub const FoldingRangeKind = enum { comment, imports, region };
pub const FoldingRange = struct {
    start: usize,
    end: usize,
    kind: ?FoldingRangeKind = null,
};
pub const FoldingRangesCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?[]const FoldingRange) void,
};
pub const FoldingRangeProvider = struct {
    context: *anyopaque,
    id: []const u8 = "",
    on_did_change: ?*@import("../../base/common/event.zig").Emitter(void) = null,
    provide_folding_ranges: *const fn (*anyopaque, Allocator, ITextModel, CancellationToken) anyerror!?[]const FoldingRange,
    request_folding_ranges: ?*const fn (*anyopaque, Allocator, ITextModel, FoldingRangesCallback) anyerror!@import("../../base/common/lifecycle.zig").IDisposable = null,
};

/// Port of `SelectionRange` from
/// `src/vs/editor/common/languages.ts`.
pub const SelectionRange = struct {
    range: Range,
};

/// Port of `SelectionRangeProvider`.
///
/// The provider allocates the returned buckets with the supplied allocator;
/// the caller decides how they are freed (the smart-select helper gives each
/// provider a temporary arena).
pub const SelectionRangesCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror![]const []const SelectionRange) void,
};

pub const SelectionRangeProvider = struct {
    context: *anyopaque,
    provide_selection_ranges: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        positions: []const Position,
        token: CancellationToken,
    ) anyerror![]const []const SelectionRange,

    request_selection_ranges: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        positions: []const Position,
        callback: SelectionRangesCallback,
    ) anyerror!@import("../../base/common/lifecycle.zig").IDisposable = null,
};

/// Port of the definition/location subset of
/// `src/vs/editor/common/languages.ts`.
pub const Location = struct {
    /// Canonical resource key (`scheme://authority/path?query#fragment`).
    /// The editor only needs identity here; the TUI has no go-to-definition
    /// surface yet.
    uri: []const u8,
    range: Range,
    /// Extension-host coordinates are retained for public API results. The
    /// destination may not have a loaded model when the provider responds.
    range_utf16: ?Range = null,
};

pub const LocationLink = struct {
    origin_selection_range: ?Range = null,
    uri: []const u8,
    range: Range,
    target_selection_range: Range,
    range_utf16: ?Range = null,
    target_selection_range_utf16: ?Range = null,
    is_location_link: bool = true,
};

pub const DefinitionProvider = struct {
    context: *anyopaque,
    requires_window_fiber: bool = false,
    provide_definition: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        token: CancellationToken,
    ) anyerror![]LocationLink,
};

pub const DeclarationProvider = struct {
    context: *anyopaque,
    requires_window_fiber: bool = false,
    provide_declaration: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        token: CancellationToken,
    ) anyerror![]LocationLink,
};

pub const ImplementationProvider = struct {
    context: *anyopaque,
    requires_window_fiber: bool = false,
    provide_implementation: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        token: CancellationToken,
    ) anyerror![]LocationLink,
};

pub const TypeDefinitionProvider = struct {
    context: *anyopaque,
    requires_window_fiber: bool = false,
    provide_type_definition: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        token: CancellationToken,
    ) anyerror![]LocationLink,
};

/// Port of `ReferenceContext` from `src/vs/editor/common/languages.ts`.
pub const ReferenceContext = struct {
    include_declaration: bool = false,
};

/// Port of `ReferenceProvider`. The provider allocates the returned locations
/// (including each URI) with the supplied allocator.
pub const ReferenceProvider = struct {
    context: *anyopaque,
    requires_window_fiber: bool = false,
    provide_references: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        reference_context: ReferenceContext,
        token: CancellationToken,
    ) anyerror![]Location,
};

/// Terminal counterpart of SymbolKinds.toIcon, shared by outline and diff
/// breadcrumbs. Document symbols use the extension API's numeric kinds; the
/// inventory's fallbacks are the glyphs the terminal used before the icon port.
pub const SymbolKinds = struct {
    pub fn terminalIcon(kind: u32) icon_presentation.Icon {
        return switch (kind) {
            0 => icon_presentation.codicon(codicons.Codicon.symbolFile, "◇"),
            1 => icon_presentation.codicon(codicons.Codicon.symbolModule, "N"),
            2 => icon_presentation.codicon(codicons.Codicon.symbolNamespace, "N").withNerdArtwork("\u{f0169}"),
            3 => icon_presentation.codicon(codicons.Codicon.symbolPackage, "N"),
            4 => icon_presentation.codicon(codicons.Codicon.symbolClass, "◇"),
            5 => icon_presentation.codicon(codicons.Codicon.symbolMethod, "ƒ"),
            6 => icon_presentation.codicon(codicons.Codicon.symbolProperty, "·"),
            7 => icon_presentation.codicon(codicons.Codicon.symbolField, "·"),
            8 => icon_presentation.codicon(codicons.Codicon.symbolConstructor, "ƒ"),
            9 => icon_presentation.codicon(codicons.Codicon.symbolEnum, "◇"),
            10 => icon_presentation.codicon(codicons.Codicon.symbolInterface, "◇"),
            11 => icon_presentation.codicon(codicons.Codicon.symbolFunction, "ƒ"),
            12 => icon_presentation.codicon(codicons.Codicon.symbolVariable, "·"),
            13 => icon_presentation.codicon(codicons.Codicon.symbolConstant, "·"),
            14 => icon_presentation.codicon(codicons.Codicon.symbolString, "◇"),
            15 => icon_presentation.codicon(codicons.Codicon.symbolNumber, "◇"),
            16 => icon_presentation.codicon(codicons.Codicon.symbolBoolean, "◇"),
            17 => icon_presentation.codicon(codicons.Codicon.symbolArray, "◇"),
            18 => icon_presentation.codicon(codicons.Codicon.symbolObject, "◇"),
            19 => icon_presentation.codicon(codicons.Codicon.symbolKey, "◇"),
            20 => icon_presentation.codicon(codicons.Codicon.symbolNull, "◇"),
            21 => icon_presentation.codicon(codicons.Codicon.symbolEnumMember, "·"),
            22 => icon_presentation.codicon(codicons.Codicon.symbolStruct, "◇"),
            23 => icon_presentation.codicon(codicons.Codicon.symbolEvent, "◇"),
            24 => icon_presentation.codicon(codicons.Codicon.symbolOperator, "◇"),
            25 => icon_presentation.codicon(codicons.Codicon.symbolTypeParameter, "◇"),
            else => icon_presentation.codicon(codicons.Codicon.symbolProperty, "◇"),
        };
    }

    pub fn terminalGlyph(kind: u32) []const u8 {
        return terminalIcon(kind).fallback;
    }

    pub fn terminalGlyphWith(kind: u32, icons: ?icon_presentation.IIconPresenter) []const u8 {
        const value = terminalIcon(kind);
        return if (icons) |presenter| presenter.resolveIcon(value) else value.fallback;
    }
};

/// Terminal counterpart of the `.codicon-symbol-*` foreground rules in
/// `src/vs/editor/contrib/symbolIcons/browser/symbolIcons.css`.
///
/// The browser assigns a CSS class to the icon element and lets the
/// stylesheet pick the theme color variable. Terminal cells carry no CSS, so
/// callers pass the codicon identity to `foregroundForIcon` and resolve the
/// returned theme color id through their palette. Icons with an explicit
/// color, and icons outside the symbol set, inherit the surrounding
/// foreground as they do in the browser.
pub const SymbolIconColors = struct {
    pub const array_foreground = "symbolIcon.arrayForeground";
    pub const boolean_foreground = "symbolIcon.booleanForeground";
    pub const class_foreground = "symbolIcon.classForeground";
    pub const color_foreground = "symbolIcon.colorForeground";
    pub const constant_foreground = "symbolIcon.constantForeground";
    pub const constructor_foreground = "symbolIcon.constructorForeground";
    pub const enumerator_foreground = "symbolIcon.enumeratorForeground";
    pub const enumerator_member_foreground = "symbolIcon.enumeratorMemberForeground";
    pub const event_foreground = "symbolIcon.eventForeground";
    pub const field_foreground = "symbolIcon.fieldForeground";
    pub const file_foreground = "symbolIcon.fileForeground";
    pub const folder_foreground = "symbolIcon.folderForeground";
    pub const function_foreground = "symbolIcon.functionForeground";
    pub const interface_foreground = "symbolIcon.interfaceForeground";
    pub const key_foreground = "symbolIcon.keyForeground";
    pub const keyword_foreground = "symbolIcon.keywordForeground";
    pub const method_foreground = "symbolIcon.methodForeground";
    pub const module_foreground = "symbolIcon.moduleForeground";
    pub const namespace_foreground = "symbolIcon.namespaceForeground";
    pub const null_foreground = "symbolIcon.nullForeground";
    pub const number_foreground = "symbolIcon.numberForeground";
    pub const object_foreground = "symbolIcon.objectForeground";
    pub const operator_foreground = "symbolIcon.operatorForeground";
    pub const package_foreground = "symbolIcon.packageForeground";
    pub const property_foreground = "symbolIcon.propertyForeground";
    pub const reference_foreground = "symbolIcon.referenceForeground";
    pub const snippet_foreground = "symbolIcon.snippetForeground";
    pub const string_foreground = "symbolIcon.stringForeground";
    pub const struct_foreground = "symbolIcon.structForeground";
    pub const text_foreground = "symbolIcon.textForeground";
    pub const type_parameter_foreground = "symbolIcon.typeParameterForeground";
    pub const unit_foreground = "symbolIcon.unitForeground";
    pub const variable_foreground = "symbolIcon.variableForeground";

    const IconColor = struct {
        icon: icon_presentation.ThemeIcon,
        color: []const u8,
    };

    const icon_colors = [_]IconColor{
        .{ .icon = codicons.Codicon.symbolArray, .color = array_foreground },
        .{ .icon = codicons.Codicon.symbolBoolean, .color = boolean_foreground },
        .{ .icon = codicons.Codicon.symbolClass, .color = class_foreground },
        .{ .icon = codicons.Codicon.symbolColor, .color = color_foreground },
        .{ .icon = codicons.Codicon.symbolConstant, .color = constant_foreground },
        .{ .icon = codicons.Codicon.symbolConstructor, .color = constructor_foreground },
        .{ .icon = codicons.Codicon.symbolEnum, .color = enumerator_foreground },
        .{ .icon = codicons.Codicon.symbolValue, .color = enumerator_foreground },
        .{ .icon = codicons.Codicon.symbolEnumMember, .color = enumerator_member_foreground },
        .{ .icon = codicons.Codicon.symbolEvent, .color = event_foreground },
        .{ .icon = codicons.Codicon.symbolField, .color = field_foreground },
        .{ .icon = codicons.Codicon.symbolFile, .color = file_foreground },
        .{ .icon = codicons.Codicon.symbolFolder, .color = folder_foreground },
        .{ .icon = codicons.Codicon.symbolFunction, .color = function_foreground },
        .{ .icon = codicons.Codicon.symbolInterface, .color = interface_foreground },
        .{ .icon = codicons.Codicon.symbolKey, .color = key_foreground },
        .{ .icon = codicons.Codicon.symbolKeyword, .color = keyword_foreground },
        .{ .icon = codicons.Codicon.symbolMethod, .color = method_foreground },
        .{ .icon = codicons.Codicon.symbolModule, .color = module_foreground },
        .{ .icon = codicons.Codicon.symbolNamespace, .color = namespace_foreground },
        .{ .icon = codicons.Codicon.symbolNull, .color = null_foreground },
        .{ .icon = codicons.Codicon.symbolNumber, .color = number_foreground },
        .{ .icon = codicons.Codicon.symbolObject, .color = object_foreground },
        .{ .icon = codicons.Codicon.symbolOperator, .color = operator_foreground },
        .{ .icon = codicons.Codicon.symbolPackage, .color = package_foreground },
        .{ .icon = codicons.Codicon.symbolProperty, .color = property_foreground },
        .{ .icon = codicons.Codicon.symbolReference, .color = reference_foreground },
        .{ .icon = codicons.Codicon.symbolSnippet, .color = snippet_foreground },
        .{ .icon = codicons.Codicon.symbolString, .color = string_foreground },
        .{ .icon = codicons.Codicon.symbolStruct, .color = struct_foreground },
        .{ .icon = codicons.Codicon.symbolText, .color = text_foreground },
        .{ .icon = codicons.Codicon.symbolTypeParameter, .color = type_parameter_foreground },
        .{ .icon = codicons.Codicon.symbolUnit, .color = unit_foreground },
        .{ .icon = codicons.Codicon.symbolVariable, .color = variable_foreground },
    };

    pub fn foregroundForIcon(icon: icon_presentation.ThemeIcon) ?[]const u8 {
        if (icon.color != null) return null;
        for (icon_colors) |entry| {
            if (std.mem.eql(u8, entry.icon.id, icon.id)) return entry.color;
        }
        return null;
    }
};

/// Port of `ILink` from `src/vs/editor/common/languages.ts`.
pub const ILink = struct {
    range: Range,
    /// Canonical resource key or command URI.
    url: ?[]const u8 = null,
    tooltip: ?[]const u8 = null,
    /// Opaque provider data used by a later resolve call.
    data: ?*anyopaque = null,
    /// Extension-host `ChainedCacheId` (`[list, index]`) for
    /// `$resolveDocumentLink`. A link without one is already complete.
    cache_id: ?[2]u32 = null,
};

/// Port of `ILinksList`.
pub const LinksList = struct {
    /// Embedded providers may supply the view column that their extension
    /// would pass to vscode.open. Valid only while the list is alive.
    pub const ViewColumn = struct {
        context: *anyopaque,
        beside: *const fn (*anyopaque, []const u8) bool,
    };
    open_to_side: ?ViewColumn = null,
    links: []const ILink = &.{},
    /// Releases the provider's retained link cache, if any.
    disposable: ?IDisposable = null,
};

pub const DocumentLinksCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?LinksList) void,
};

pub const ResolveDocumentLinkCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?ILink) void,
};

/// Port of `LinkProvider`.
pub const LinkProvider = struct {
    context: *anyopaque,
    provide_links: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        token: CancellationToken,
    ) anyerror!?LinksList,
    request_links: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        callback: DocumentLinksCallback,
    ) anyerror!?IDisposable = null,
    resolve_link: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        link: ILink,
        token: CancellationToken,
    ) anyerror!?ILink = null,
    request_resolve_link: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        link: ILink,
        callback: ResolveDocumentLinkCallback,
    ) anyerror!?IDisposable = null,
};

/// Port of `DocumentSymbol` from `src/vs/editor/common/languages.ts`.
/// Children own their fields through the allocator supplied to the provider.
pub const DocumentSymbol = struct {
    name: []const u8,
    detail: []const u8 = "",
    kind: u32,
    tags: []const u32 = &.{},
    container_name: ?[]const u8 = null,
    range: Range,
    selection_range: Range,
    children: []const DocumentSymbol = &.{},
};

/// Terminal continuation for a provider Promise. Results live in the
/// request allocator. Disposing the pending request prevents delivery.
pub const DocumentSymbolCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, []const DocumentSymbol) void,
};

pub const DocumentSymbolProvider = struct {
    context: *anyopaque,
    /// Registry object identity (upstream compares provider objects by
    /// reference). A newly registered copy must not reuse an outline cache.
    registration_time: ?u64 = null,
    display_name: []const u8 = "",
    request_document_symbols: ?*const fn (*anyopaque, Allocator, ITextModel, DocumentSymbolCallback) anyerror!?@import("../../base/common/lifecycle.zig").IDisposable = null,
    provide_document_symbols: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        token: CancellationToken,
    ) anyerror![]const DocumentSymbol,
};

pub const TextEdit = struct {
    range: Range,
    text: []const u8,
};

pub const FormattingOptions = struct {
    tab_size: u32,
    insert_spaces: bool,
};

pub const DocumentFormattingEditProvider = struct {
    context: *anyopaque,
    requires_window_fiber: bool = false,
    extension_id: []const u8 = "",
    display_name: []const u8 = "",
    provide_document_formatting_edits: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        options: FormattingOptions,
        token: CancellationToken,
    ) anyerror![]const TextEdit,
};

pub const DocumentRangeFormattingEditProvider = struct {
    context: *anyopaque,
    requires_window_fiber: bool = false,
    extension_id: []const u8 = "",
    display_name: []const u8 = "",
    provide_document_range_formatting_edits: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        range: Range,
        options: FormattingOptions,
        token: CancellationToken,
    ) anyerror![]const TextEdit,
};

pub const OnTypeFormattingEditProvider = struct {
    context: *anyopaque,
    extension_id: []const u8 = "",
    auto_format_trigger_characters: []const []const u8 = &.{},
    provide_on_type_formatting_edits: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        ch: []const u8,
        options: FormattingOptions,
        token: CancellationToken,
    ) anyerror![]const TextEdit,
};

pub const Command = struct {
    id: []const u8,
    title: []const u8 = "",
    /// Tooltip text (`Command.tooltip`), shown as the CodeLens title attribute.
    tooltip: ?[]const u8 = null,
    arguments: ?std.json.Value = null,
};

/// Native ICommandService execution of a language-provider command DTO.
pub const provider_command_host_id = @import("../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(CommandHost, "providerCommandHost");

pub const CommandHost = struct {
    context: *anyopaque,
    execute: *const fn (*anyopaque, Command) anyerror!void,
    /// Terminal counterpart of `ICommandService.executeCommand` returning a
    /// Thenable: invokes `finish` once the command settles.
    execute_with_completion: ?*const fn (*anyopaque, Command, CommandCompletion) anyerror!void = null,
};

pub const CommandCompletion = @import("../../platform/commands/common/commands.zig").Completion;

/// CodeLens and CodeLensList from languages.ts. Provider data is opaque to
/// the editor, allowing the extension-host adapter to retain its cache ID.
pub const CodeLens = struct {
    range: Range,
    command: ?Command = null,
    provider_data: ?std.json.Value = null,
};

pub const CodeLensList = struct {
    lenses: []const CodeLens = &.{},
    disposable: ?@import("../../base/common/lifecycle.zig").IDisposable = null,
};

pub const CodeLensCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?CodeLensList) void,
};

pub const CodeLensResolveCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, ?CodeLens) void,
};

pub const CodeLensProvider = struct {
    context: *anyopaque,
    on_did_change: ?*@import("../../base/common/event.zig").Emitter(void) = null,
    provide_code_lenses: *const fn (*anyopaque, Allocator, ITextModel, CancellationToken) anyerror!?CodeLensList,
    request_code_lenses: ?*const fn (*anyopaque, Allocator, ITextModel, CodeLensCallback) anyerror!?@import("../../base/common/lifecycle.zig").IDisposable = null,
    resolve_code_lens: ?*const fn (*anyopaque, Allocator, ITextModel, CodeLens, CancellationToken) anyerror!?CodeLens = null,
    request_resolve_code_lens: ?*const fn (*anyopaque, Allocator, ITextModel, CodeLens, CodeLensResolveCallback) anyerror!?@import("../../base/common/lifecycle.zig").IDisposable = null,
};

/// Resource edit contracts from `languages.ts`. A foreign text range stays
/// in UTF-16 until the target model is resolved; native producers use the
/// editor's 1-based UTF-8 columns.
pub const WorkspaceEditMetadata = struct {
    needs_confirmation: bool = false,
    label: []const u8 = "",
    description: ?[]const u8 = null,
};
pub const WorkspaceTextEdit = struct {
    resource: std.Uri,
    range: ?Range = null,
    text: []const u8 = "",
    column_encoding: enum { utf8, utf16 } = .utf8,
    eol: ?@import("core/misc/eolCounter.zig").EOL = null,
    insert_as_snippet: bool = false,
    keep_whitespace: bool = false,
    version_id: ?u32 = null,
    metadata: ?WorkspaceEditMetadata = null,
};
pub const WorkspaceFileEditOptions = struct {
    overwrite: ?bool = null,
    ignore_if_not_exists: bool = false,
    ignore_if_exists: bool = false,
    recursive: bool = false,
    copy: bool = false,
    folder: bool = false,
    skip_trash_bin: bool = false,
    max_size: ?usize = null,
    contents: ?[]const u8 = null,
};
pub const WorkspaceFileEdit = struct {
    old_resource: ?std.Uri = null,
    new_resource: ?std.Uri = null,
    options: WorkspaceFileEditOptions = .{},
    metadata: ?WorkspaceEditMetadata = null,
};
pub const WorkspaceResourceEdit = union(enum) { text: WorkspaceTextEdit, file: WorkspaceFileEdit };
pub const WorkspaceEdit = struct { edits: []const WorkspaceResourceEdit = &.{} };

/// Upstream prepareRename and workspace-edit results preserve provider rejection messages.
pub const RenameLocation = struct { range: ?Range = null, text: []const u8 = "", reject_reason: ?[]const u8 = null };
pub const RenameEdit = struct { edit: WorkspaceEdit = .{}, reject_reason: ?[]const u8 = null };
pub const RenameLocationCallback = struct { context: *anyopaque, complete: *const fn (*anyopaque, anyerror!?RenameLocation) void };
pub const RenameEditCallback = struct { context: *anyopaque, complete: *const fn (*anyopaque, anyerror!?RenameEdit) void };
pub const RenameProvider = struct {
    context: *anyopaque,
    resolve_rename_location: ?*const fn (*anyopaque, Allocator, ITextModel, Position, CancellationToken) anyerror!?RenameLocation = null,
    provide_rename_edits: *const fn (*anyopaque, Allocator, ITextModel, Position, []const u8, CancellationToken) anyerror!?RenameEdit,
    request_rename_location: ?*const fn (*anyopaque, Allocator, ITextModel, Position, RenameLocationCallback) anyerror!@import("../../base/common/lifecycle.zig").IDisposable = null,
    request_rename_edits: ?*const fn (*anyopaque, Allocator, ITextModel, Position, []const u8, RenameEditCallback) anyerror!@import("../../base/common/lifecycle.zig").IDisposable = null,
};

/// Port of the code-action contracts in `languages.ts`. Workspace edit DTOs
/// remain at the extension-host boundary until revived by the bulk-edit service.
pub const CodeAction = struct {
    title: []const u8,
    kind: ?[]const u8 = null,
    is_preferred: bool = false,
    is_ai: bool = false,
    is_synthetic: bool = false,
    diagnostics: []const @import("../../platform/markers/common/markers.zig").MarkerData = &.{},
    ranges: []const Range = &.{},
    cache_id: ?struct { list: u32, index: u32 } = null,
    disabled: ?[]const u8 = null,
    command: ?Command = null,
    edit: ?WorkspaceEdit = null,
    edit_json: ?std.json.Value = null,
};

pub const CodeActionList = struct {
    actions: []const CodeAction = &.{},
    disposable: ?@import("../../base/common/lifecycle.zig").IDisposable = null,
};

pub const CodeActionTriggerType = enum(u8) { Invoke = 1, Auto = 2 };
pub const CodeActionDocumentation = struct { kind: []const u8, command: Command };
pub const CodeActionCallback = struct { context: *anyopaque, complete: *const fn (*anyopaque, anyerror!CodeActionList) void };
pub const ResolveCodeActionCallback = struct { context: *anyopaque, complete: *const fn (*anyopaque, anyerror!?CodeAction) void };

pub const CodeActionContext = struct {
    selection: ?@import("core/selection.zig").Selection = null,
    only: ?[]const u8 = null,
    trigger_kind: u8 = 1,
    diagnostics: ?std.json.Value = null,
};

pub const CodeActionProvider = struct {
    context: *anyopaque,
    display_name: []const u8 = "",
    extension_id: []const u8 = "",
    provided_kinds: ?[]const []const u8 = null,
    documentation: []const CodeActionDocumentation = &.{},
    request_code_actions: ?*const fn (*anyopaque, Allocator, ITextModel, Range, CodeActionContext, CancellationToken, CodeActionCallback) anyerror!?@import("../../base/common/lifecycle.zig").IDisposable = null,
    resolve_code_action: ?*const fn (*anyopaque, Allocator, CodeAction, CancellationToken) anyerror!?CodeAction = null,
    request_resolve_code_action: ?*const fn (*anyopaque, Allocator, CodeAction, CancellationToken, ResolveCodeActionCallback) anyerror!?@import("../../base/common/lifecycle.zig").IDisposable = null,
    provide_code_actions: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        range: Range,
        action_context: CodeActionContext,
        token: CancellationToken,
    ) anyerror!CodeActionList,
};

/// Port of the `string | { readonly snippet: string }` insert-text union from
/// `DocumentPasteEdit`/`DocumentDropEdit`. `plain` text is escaped before it is
/// applied as a snippet; `snippet` is inserted verbatim.
pub const DocumentInsertText = union(enum) {
    plain: []const u8,
    snippet: []const u8,
};

/// Port of `DropYieldTo` from `src/vs/editor/common/languages.ts`.
pub const DropYieldTo = union(enum) {
    kind: HierarchicalKind,
    mime_type: []const u8,
};

/// Common projection consumed by `sortEditsByYieldTo`.
pub const DropOrPasteEditMetadata = struct {
    kind: ?HierarchicalKind,
    handled_mime_type: ?[]const u8,
    yield_to: []const DropYieldTo,
};

/// Port of `DocumentPasteEdit`.
pub const DocumentPasteEdit = struct {
    title: []const u8,
    kind: HierarchicalKind = HierarchicalKind.Empty,
    handled_mime_type: ?[]const u8 = null,
    yield_to: ?[]const DropYieldTo = null,
    insert_text: DocumentInsertText = .{ .plain = "" },
    additional_edit: ?WorkspaceEdit = null,

    pub fn yieldMetadata(self: DocumentPasteEdit) DropOrPasteEditMetadata {
        return .{
            .kind = self.kind,
            .handled_mime_type = self.handled_mime_type,
            .yield_to = self.yield_to orelse &.{},
        };
    }
};

/// Port of `DocumentPasteTriggerKind`.
pub const DocumentPasteTriggerKind = enum(u8) {
    Automatic = 0,
    PasteAs = 1,
};

/// Port of `DocumentPasteContext`.
pub const DocumentPasteContext = struct {
    only: ?HierarchicalKind = null,
    trigger_kind: DocumentPasteTriggerKind = .Automatic,
};

/// Port of `DocumentPasteEditsSession`. The provider keeps the edits and their
/// backing strings alive until `disposable` is released by the consumer.
pub const DocumentPasteEditsSession = struct {
    edits: []const DocumentPasteEdit = &.{},
    disposable: IDisposable = .none,

    pub fn dispose(self: *DocumentPasteEditsSession) void {
        self.disposable.dispose();
        self.disposable = .none;
    }
};

pub const PrepareDocumentPasteCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?data_transfer.VSDataTransfer) void,
};

pub const DocumentPasteEditsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?DocumentPasteEditsSession) void,
};

pub const DocumentPasteEditResolveCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!DocumentPasteEdit) void,
};

/// Port of `DocumentPasteEditProvider`. The optional synchronous entry points
/// are native conveniences; the request callbacks preserve upstream's
/// asynchronous `Promise` ownership, including the disposable that cancels a
/// still-pending provider request.
pub const DocumentPasteEditProvider = struct {
    context: *anyopaque,
    id: ?[]const u8 = null,
    copy_mime_types: []const []const u8 = &.{},
    paste_mime_types: []const []const u8 = &.{},
    provided_paste_edit_kinds: []const HierarchicalKind = &.{},
    prepare_document_paste: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        ranges: []const Range,
        data: *const data_transfer.VSDataTransfer,
        token: CancellationToken,
        callback: PrepareDocumentPasteCallback,
    ) anyerror!?IDisposable = null,
    provide_document_paste_edits: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        ranges: []const Range,
        data: *const data_transfer.VSDataTransfer,
        paste_context: DocumentPasteContext,
        token: CancellationToken,
        callback: DocumentPasteEditsCallback,
    ) anyerror!?IDisposable = null,
    resolve_document_paste_edit: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        edit: DocumentPasteEdit,
        token: CancellationToken,
        callback: DocumentPasteEditResolveCallback,
    ) anyerror!?IDisposable = null,
};

/// Port of `DocumentDropEdit`.
pub const DocumentDropEdit = struct {
    title: []const u8,
    kind: ?HierarchicalKind = null,
    handled_mime_type: ?[]const u8 = null,
    yield_to: ?[]const DropYieldTo = null,
    insert_text: DocumentInsertText = .{ .plain = "" },
    additional_edit: ?WorkspaceEdit = null,

    pub fn yieldMetadata(self: DocumentDropEdit) DropOrPasteEditMetadata {
        return .{
            .kind = self.kind,
            .handled_mime_type = self.handled_mime_type,
            .yield_to = self.yield_to orelse &.{},
        };
    }
};

/// Port of `DocumentDropEditsSession`.
pub const DocumentDropEditsSession = struct {
    edits: []const DocumentDropEdit = &.{},
    disposable: IDisposable = .none,

    pub fn dispose(self: *DocumentDropEditsSession) void {
        self.disposable.dispose();
        self.disposable = .none;
    }
};

pub const DocumentDropEditsCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!?DocumentDropEditsSession) void,
};

pub const DocumentDropEditResolveCallback = struct {
    context: *anyopaque,
    complete: *const fn (*anyopaque, anyerror!DocumentDropEdit) void,
};

/// Port of `DocumentDropEditProvider`.
pub const DocumentDropEditProvider = struct {
    context: *anyopaque,
    id: ?[]const u8 = null,
    drop_mime_types: ?[]const []const u8 = null,
    provided_drop_edit_kinds: []const HierarchicalKind = &.{},
    provide_document_drop_edits: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        data: *const data_transfer.VSDataTransfer,
        token: CancellationToken,
        callback: DocumentDropEditsCallback,
    ) anyerror!?IDisposable,
    resolve_document_drop_edit: ?*const fn (
        context: *anyopaque,
        allocator: Allocator,
        edit: DocumentDropEdit,
        token: CancellationToken,
        callback: DocumentDropEditResolveCallback,
    ) anyerror!?IDisposable = null,
};

test "IColorInformation: holds a range and a color" {
    const information = IColorInformation{
        .range = Range.init(1, 1, 1, 7),
        .color = .{ .red = 1, .green = 0.5, .blue = 0, .alpha = 1 },
    };
    try std.testing.expectEqual(@as(usize, 6), information.range.endColumn - information.range.startColumn);
    try std.testing.expectEqual(@as(f32, 0.5), information.color.green);
}

// The caller supplies a request arena, including for text edits and patterns.
pub const LinkedEditingRanges = struct {
    ranges: []const Range,
    word_pattern: ?[]const u8 = null,
    ignore_case: bool = false,
};
pub const LinkedEditingRangeProvider = struct {
    context: *anyopaque,
    provide_linked_editing_ranges: *const fn (*anyopaque, Allocator, ITextModel, Position, CancellationToken) anyerror!?LinkedEditingRanges,
};
pub const IColorPresentation = struct {
    label: []const u8,
    text_edit: ?TextEdit = null,
    additional_text_edits: []const TextEdit = &.{},
};
pub const DocumentColorProvider = struct {
    context: *anyopaque,
    is_default: bool = false,
    provide_document_colors: *const fn (*anyopaque, Allocator, ITextModel, CancellationToken) anyerror!?[]const IColorInformation,
    provide_color_presentations: *const fn (*anyopaque, Allocator, ITextModel, IColorInformation, CancellationToken) anyerror!?[]const IColorPresentation,
};
