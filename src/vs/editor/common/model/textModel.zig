// Port of `src/vs/editor/common/model/textModel.ts`.
//
// All columns and offsets are UTF-8 bytes (see AGENTS.md). Font decorations
// are not tracked because the terminal has one font/size/line height; the
// parameter is documented on the decoration provider instead.
// Native decoration sinks also use nonzero owner IDs for shared decorations.
// Injected text uses ModelDecoration.visibleTo like the other view queries,
// so only editor-scoped decorations are restricted to the owning widget.
const std = @import("std");
const Uri = std.Uri;
const unicode = std.unicode;
const Position = @import("../core/position.zig").Position;
const fmt = std.fmt;
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const Model = @import("../model.zig");
const TextModelCreationOptions = Model.TextModelCreationOptions;
const EOL = @import("../core/misc/eolCounter.zig").EOL;
const EndOfLinePreference = Model.EndOfLinePreference;
const TextModelResolvedOptions = Model.TextModelResolvedOptions;
const TextModelUpdateOptions = Model.TextModelUpdateOptions;
const ValidEditOperation = Model.ValidEditOperation;
const IdentifiedSingleEditOperation = Model.IdentifiedSingleEditOperation;
const ValidAnnotatedEditOperation = Model.ValidAnnotatedEditOperation;
const ModelDecoration = Model.ModelDecoration;
const ModelDecorationOptions = Model.ModelDecorationOptions;
const ModelDeltaDecoration = Model.ModelDeltaDecoration;
const SearchData = Model.SearchData;
const FindMatch = Model.FindMatch;
const ModelContentChangedEvent = @import("../textModelEvents.zig").ModelContentChangedEvent;
const LanguageConfigurationServiceChangeEvent = @import("../languages/languageConfigurationRegistry.zig").LanguageConfigurationServiceChangeEvent;
const LanguageConfigurationService = @import("../languages/languageConfigurationRegistry.zig").LanguageConfigurationService;
const ModelRawContentChangedEvent = @import("../textModelEvents.zig").ModelRawContentChangedEvent;
const PieceTreeTextBuffer = @import("./pieceTreeTextBuffer/pieceTreeTextBuffer.zig").PieceTreeTextBuffer;
const EditStack = @import("./editStack.zig").EditStack;
const EditStackElement = @import("./editStack.zig").EditStackElement;
const CursorStateComputer = @import("./editStack.zig").CursorStateComputer;
const IntervalTree = @import("intervalTree.zig").IntervalTree;
const IntervalNode = @import("intervalTree.zig").IntervalNode;
const recomputeMaxEnd = @import("intervalTree.zig").recomputeMaxEnd;
const PieceTreeBufferBuilder = @import("./pieceTreeTextBuffer/pieceTreeTextBufferBuilder.zig").PieceTreeBufferBuilder;
const PieceTreeTextBufferFactory = @import("./pieceTreeTextBuffer/pieceTreeTextBufferBuilder.zig").PieceTreeTextBufferFactory;
const Io = std.Io;
const Range = @import("../core/range.zig").Range;
const TextChange = @import("../core/textChange.zig").TextChange;
const Selection = @import("../core/selection.zig").Selection;
const guessIndentation = @import("./indentationGuesser.zig").guessIndentation;
const GuessedIndentation = @import("./indentationGuesser.zig").GuessedIndentation;
const ResourceEditStackSnapshot = @import("../../../platform/undoRedo/common/undoRedo.zig").ResourceEditStackSnapshot;
const PieceTreeSnapshot = @import("./pieceTreeTextBuffer/pieceTreeTextBuffer.zig").PieceTreeSnapshot;
const UndoRedoService = @import("../../../platform/undoRedo/common/undoRedoService.zig").UndoRedoService;
const strings = @import("../../../base/common/strings.zig");
const ModelRawChange = @import("../textModelEvents.zig").ModelRawChange;
const ModelRawEOLChanged = @import("../textModelEvents.zig").ModelRawEOLChanged;
const ModelContentChange = @import("../textModelEvents.zig").ModelContentChange;
const UndoRedoGroup = @import("../../../platform/undoRedo/common/undoRedo.zig").UndoRedoGroup;
const countEOL = @import("../core/misc/eolCounter.zig").countEOL;
const LineInjectedText = @import("../textModelEvents.zig").LineInjectedText;
const ModelRawLineChanged = @import("../textModelEvents.zig").ModelRawLineChanged;
const ModelRawLinesDeleted = @import("../textModelEvents.zig").ModelRawLinesDeleted;
const ModelRawLinesInserted = @import("../textModelEvents.zig").ModelRawLinesInserted;
const ModelDecorationsChangedEvent = @import("../textModelEvents.zig").ModelDecorationsChangedEvent;
const InternalModelContentChangeEvent = @import("../textModelEvents.zig").InternalModelContentChangeEvent;
const ModelOptionsChangedEvent = @import("../textModelEvents.zig").ModelOptionsChangedEvent;
const ModelInjectedTextChangedEvent = @import("../textModelEvents.zig").ModelInjectedTextChangedEvent;
const ModelLineHeightChangedEvent = @import("../textModelEvents.zig").ModelLineHeightChangedEvent;
const ModelLineHeightChanged = @import("../textModelEvents.zig").ModelLineHeightChanged;
const ArrayQueue = @import("../../../base/common/arrays.zig").ArrayQueue;
const Set = @import("../../../base/common/collections.zig").Set;
const SetWithKey = @import("../../../base/common/collections.zig").SetWithKey;
const Emitter = @import("../../../base/common/event.zig").Emitter;
const IndentSize = Model.IndentSize;
const TrackedRangeStickiness = Model.TrackedRangeStickiness;
const ModelDecorationOverviewRulerOptions = Model.ModelDecorationOverviewRulerOptions;
const ModelDecorationMinimapOptions = Model.ModelDecorationMinimapOptions;
const ModelDecorationGlyphMarginOptions = Model.ModelDecorationGlyphMarginOptions;
const InjectedTextOptions = Model.InjectedTextOptions;
const InjectedTextCursorStops = Model.InjectedTextCursorStops;
const utils = @import("../../../base/common/utils.zig");
const Rg = @import("../core/range.zig");
const SearchParams = @import("./textModelSearch.zig").SearchParams;
const TextModelSearch = @import("./textModelSearch.zig").TextModelSearch;
const String = @import("../../../base/common/strings.zig").String;
const TokenizationTextModelPart = @import("./tokens/tokenizationTextModelPart.zig").TokenizationTextModelPart;
const BracketPairsTextModelPart = @import("./bracketPairsTextModelPart/bracketPairsImpl.zig").BracketPairsTextModelPart;
const GuidesTextModelPart = @import("./guidesTextModelPart.zig").GuidesTextModelPart;
const BracketInfo = @import("./bracketPairsTextModelPart/bracketPairsImpl.zig").BracketInfo;
const BracketPairInfo = @import("./bracketPairsTextModelPart/bracketPairsImpl.zig").BracketPairInfo;
const BracketPairWithMinIndentationInfo = @import("./bracketPairsTextModelPart/bracketPairsImpl.zig").BracketPairWithMinIndentationInfo;
const ColorizedBracketPairsDecorationProvider = @import("./bracketPairsTextModelPart/colorizedBracketPairsDecorationProvider.zig").ColorizedBracketPairsDecorationProvider;
const WordAtPosition = @import("../../../base/common/utils.zig").WordAtPosition;
const ModelTokensChangedEvent = @import("../textModelEvents.zig").ModelTokensChangedEvent;
const AttachedViews = @import("./tokens/abstractSyntaxTokenBackend.zig").AttachedViews;
const LanguageService = @import("../services/languageService.zig").LanguageService;
const LanguageIdCodec = @import("../languages.zig").LanguageIdCodec;
const ModelLanguageChangedEvent = @import("../textModelEvents.zig").ModelLanguageChangedEvent;
const ModelLanguageConfigurationChangedEvent = @import("../textModelEvents.zig").ModelLanguageConfigurationChangedEvent;
const BackgroundTokenizationState = @import("./tokens/abstractSyntaxTokenBackend.zig").BackgroundTokenizationState;
const AttachedView = @import("./tokens/abstractSyntaxTokenBackend.zig").AttachedView;
const LineTokens = @import("../tokens/lineTokens.zig").LineTokens;
const SparseMultilineTokens = @import("../tokens/sparseMultilineTokens.zig").SparseMultilineTokens;
const StandardTokenType = @import("../encodedTokenAttributes.zig").StandardTokenType;

const LIMIT_FIND_COUNT = 999;
const LONG_LINE_BOUNDARY = 10000;
const LINE_HEIGHT_CEILING = 300;

const StringOffsetValidationType = enum {
    // Even allowed in utf8 codepoint
    Relaxed,
    // Not allowed in utf8 codepoint
    Strict,
};

const TRACKED_RANGE_OPTIONS = [_]*const ModelDecorationOptions{
    &ModelDecorationOptions.init("tracked-range-always-grows-when-typing-at-edges", TrackedRangeStickiness.AlwaysGrowsWhenTypingAtEdges),
    &ModelDecorationOptions.init("tracked-range-never-grows-when-typing-at-edges", TrackedRangeStickiness.NeverGrowsWhenTypingAtEdges),
    &ModelDecorationOptions.init("tracked-range-grows-only-when-typing-before", TrackedRangeStickiness.GrowsOnlyWhenTypingBefore),
    &ModelDecorationOptions.init("tracked-range-grows-only-when-typing-after", TrackedRangeStickiness.GrowsOnlyWhenTypingAfter),
};

pub const TextModelSnapshot = struct {
    _source: PieceTreeSnapshot,
    _eos: bool,
    pub fn init(source: PieceTreeSnapshot) TextModelSnapshot {
        return TextModelSnapshot{ ._source = source, ._eos = false };
    }

    pub fn deinit(self: *TextModelSnapshot) void {
        self._source.deinit();
    }

    pub fn read(self: *TextModelSnapshot) !?[]const u8 {
        if (self._eos) {
            return null;
        }

        const allocator = self._source.allocator;
        var result: std.ArrayList([]const u8) = .empty;
        defer result.deinit(allocator);
        var result_len: usize = 0;

        while (true) {
            const tmp = self._source.read();
            if (tmp == null) {
                // end-of-stream
                self._eos = true;
                if (result_len == 0) {
                    return null;
                } else {
                    return try std.mem.concat(allocator, u8, result.items);
                }
            }

            if (tmp) |_tmp| {
                if (_tmp.len > 0) {
                    try result.append(allocator, _tmp);
                    result_len += _tmp.len;
                }
            }

            if (result_len >= 64 * 1024) {
                return try std.mem.concat(allocator, u8, result.items);
            }
        }
    }
};

pub const TextModel = struct {
    pub fn interface(self: *TextModel) Model.ITextModel {
        return .{ .context = self, .vtable = &model_vtable };
    }

    const model_vtable = Model.ITextModel.VTable{
        .isTooLargeForSyncing = struct {
            fn call(context: *anyopaque) bool {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.isTooLargeForSyncing();
            }
        }.call,
        .isTooLargeForTokenization = struct {
            fn call(context: *anyopaque) bool {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.isTooLargeForTokenization();
            }
        }.call,
        .mightContainNonBasicASCII = struct {
            fn call(context: *anyopaque) bool {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.mightContainNonBasicASCII();
            }
        }.call,
        .hasAccurateTokensForLine = struct {
            fn call(context: *anyopaque, lineNumber: usize) bool {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.hasAccurateTokensForLine(lineNumber);
            }
        }.call,
        .getAllocator = struct {
            fn call(context: *anyopaque) Allocator {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getAllocator();
            }
        }.call,
        .findMatches = struct {
            fn call(context: *anyopaque, searchString: []const u8, rawSearchScope: ?[]Range, isRegex: bool, matchCase: bool, wordSeparators: ?[]u8, captureMatches: bool, limitResultCount: usize) anyerror!std.ArrayList(FindMatch) {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.findMatches(searchString, rawSearchScope, isRegex, matchCase, wordSeparators, captureMatches, limitResultCount);
            }
        }.call,
        .findNextBracket = struct {
            fn call(context: *anyopaque, position: Position) ?BracketInfo {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.bracketPairs().findNextBracket(position);
            }
        }.call,
        .findPrevBracket = struct {
            fn call(context: *anyopaque, position: Position) ?BracketInfo {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.bracketPairs().findPrevBracket(position);
            }
        }.call,
        .getLanguageConfigurationService = struct {
            fn call(context: *anyopaque) *LanguageConfigurationService {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.bracketPairs().languageConfigurationService;
            }
        }.call,
        .uri = struct {
            fn call(context: *anyopaque) Uri {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.uri();
            }
        }.call,
        .clockIo = struct {
            fn call(context: *anyopaque) Io {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.clockIo();
            }
        }.call,
        .getLanguageId = struct {
            fn call(context: *anyopaque) []const u8 {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getLanguageId();
            }
        }.call,
        .getVersionId = struct {
            fn call(context: *anyopaque) u32 {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getVersionId();
            }
        }.call,
        .getAlternativeVersionId = struct {
            fn call(context: *anyopaque) u32 {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getAlternativeVersionId();
            }
        }.call,
        .getLineCount = struct {
            fn call(context: *anyopaque) usize {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getLineCount();
            }
        }.call,
        .getLineLength = struct {
            fn call(context: *anyopaque, lineNumber: usize) usize {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getLineLength(lineNumber);
            }
        }.call,
        .getLineMaxColumn = struct {
            fn call(context: *anyopaque, lineNumber: usize) usize {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getLineMaxColumn(lineNumber);
            }
        }.call,
        .getLineContent = struct {
            fn call(context: *anyopaque, lineNumber: usize) anyerror!String {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getLineContent(lineNumber);
            }
        }.call,
        .getValue = struct {
            fn call(context: *anyopaque, eol: ?EndOfLinePreference, preserveBOM: bool) anyerror!String {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getValue(eol, preserveBOM);
            }
        }.call,
        .getValueInRange = struct {
            fn call(context: *anyopaque, rawRange: Range, eol: ?EndOfLinePreference) anyerror!String {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getValueInRange(rawRange, eol);
            }
        }.call,
        .getWordAtPosition = struct {
            fn call(context: *anyopaque, position: Position) ?WordAtPosition {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getWordAtPosition(position);
            }
        }.call,
        .getWordUntilPosition = struct {
            fn call(context: *anyopaque, position: Position) WordAtPosition {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getWordUntilPosition(position);
            }
        }.call,
        .validatePosition = struct {
            fn call(context: *anyopaque, position: Position) Position {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.validatePosition(position);
            }
        }.call,
        .validateRange = struct {
            fn call(context: *anyopaque, _range: Range) Range {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.validateRange(_range);
            }
        }.call,
        .getOffsetAt = struct {
            fn call(context: *anyopaque, rawPosition: Position) usize {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getOffsetAt(rawPosition);
            }
        }.call,
        .getPositionAt = struct {
            fn call(context: *anyopaque, rawOffset: usize) Position {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getPositionAt(rawOffset);
            }
        }.call,
        .getFullModelRange = struct {
            fn call(context: *anyopaque) Range {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getFullModelRange();
            }
        }.call,
        .getEOL = struct {
            fn call(context: *anyopaque) EOL {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getEOL();
            }
        }.call,
        .getOptions = struct {
            fn call(context: *anyopaque) TextModelResolvedOptions {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getOptions();
            }
        }.call,
        .forceTokenization = struct {
            fn call(context: *anyopaque, lineNumber: usize) void {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.forceTokenization(lineNumber);
            }
        }.call,
        .isCheapToTokenize = struct {
            fn call(context: *anyopaque, lineNumber: usize) bool {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.isCheapToTokenize(lineNumber);
            }
        }.call,
        .getLanguageIdAtPosition = struct {
            fn call(context: *anyopaque, lineNumber: usize, column: usize) []const u8 {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getLanguageIdAtPosition(lineNumber, column);
            }
        }.call,
        .getLineFirstNonWhitespaceColumn = struct {
            fn call(context: *anyopaque, lineNumber: usize) anyerror!usize {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getLineFirstNonWhitespaceColumn(lineNumber);
            }
        }.call,
        .getLineLastNonWhitespaceColumn = struct {
            fn call(context: *anyopaque, lineNumber: usize) anyerror!usize {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getLineLastNonWhitespaceColumn(lineNumber);
            }
        }.call,
        .getValueLength = struct {
            fn call(context: *anyopaque, eol: ?EndOfLinePreference, preserveBOM: bool) usize {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.getValueLength(eol, preserveBOM);
            }
        }.call,
        .id = struct {
            fn call(context: *anyopaque) []const u8 {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.id;
            }
        }.call,
        .isDisposed = struct {
            fn call(context: *anyopaque) bool {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model._isDisposing();
            }
        }.call,
        .getLineTokens = struct {
            fn call(context: *anyopaque, line: usize) anyerror!LineTokens {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.tokenization().getLineTokens(line);
            }
        }.call,
        .encodedLanguageId = struct {
            fn call(context: *anyopaque) anyerror!u8 {
                const model: *TextModel = @ptrCast(@alignCast(context));
                return model.tokenization().tokens.super._languageIdCodec.encodeLanguageId(model.getLanguageId());
            }
        }.call,
    };

    var MODEL_ID: u64 = 0;
    const MODEL_SYNC_LIMIT = 50 * 1024 * 1024; // 50 MB,  // used in tests
    const LARGE_FILE_SIZE_THRESHOLD = 20 * 1024 * 1024; // 20 MB;
    const LARGE_FILE_LINE_COUNT_THRESHOLD = 300 * 1000; // 300K lines
    const LARGE_FILE_HEAP_OPERATION_THRESHOLD = 256 * 1024 * 1024; // 256M characters, usually ~> 512MB memory usage

    io: Io,
    window_io: ?Io = null,
    id: []const u8,
    isForSimpleWidget: bool,
    _associatedResource: Uri,
    _attachedEditorCount: usize,
    _buffer: PieceTreeTextBuffer,
    _options: TextModelResolvedOptions,
    // languageSelectionListener: MutableDisposable(IDisposable),

    __isDisposing: bool,
    _versionId: u32,
    _alternativeVersionId: u32,
    _initialUndoRedoSnapshot: ?ResourceEditStackSnapshot,
    _isTooLargeForSyncing: bool,
    _isTooLargeForTokenization: bool,
    _isTooLargeForHeapOperation: bool,

    //#region Editing
    _commandManager: EditStack,
    _isUndoing: bool,
    _isRedoing: bool,
    _trimAutoWhitespaceLines: ?std.ArrayList(usize),
    //#endregion

    //#region Decorations
    // Used to workaround broken clients that might attempt using a decoration id generated by a different model.
    // It is not globally unique in order to limit it to one character.
    _instanceId: u8,
    _deltaDecorationCallCnt: usize,
    _lastDecorationId: u32,
    _decorations: std.AutoHashMap(u64, *IntervalNode),
    _decorationsTree: DecorationsTrees,
    _decorationProvider: ColorizedBracketPairsDecorationProvider,
    _bracketPairs: BracketPairsTextModelPart,
    _guides: GuidesTextModelPart,
    //#endregion

    _languageService: *LanguageService,
    _tokenizationTextModelPart: TokenizationTextModelPart,
    _attachedViews: AttachedViews,

    _undoRedoService: *UndoRedoService,
    //#region Events
    _onWillDispose: Emitter(void),
    _onDidChangeDecorations: DidChangeDecorationsEmitter,
    _onDidChangeOptions: Emitter(ModelOptionsChangedEvent),
    _onDidChangeAttached: Emitter(void),
    _onDidChangeInjectedText: Emitter(ModelInjectedTextChangedEvent),
    _onDidChangeLineHeight: Emitter(ModelLineHeightChangedEvent),
    _viewModels: Emitter(InternalModelContentChangeEvent),
    _eventEmitter: DidChangeContentEmitter,
    //#endregion

    pub fn tokenization(self: *TextModel) *TokenizationTextModelPart {
        return &self._tokenizationTextModelPart;
    }

    pub fn listenDidChangeTokens(self: *TextModel, ctx: anytype, comptime callback: fn (ModelTokensChangedEvent, @TypeOf(ctx)) anyerror!void) !@import("../../../base/common/event.zig").SignalSubscription {
        return self._tokenizationTextModelPart._onDidChangeTokens.listenDisposable(ctx, callback);
    }

    pub fn onDidChangeTokens(self: *TextModel, callback: fn (ModelTokensChangedEvent) void) !void {
        try self._tokenizationTextModelPart.onDidChangeTokens(callback);
    }

    pub fn onDidChangeDecorationsWithContext(self: *TextModel, ctx: anytype, callback: fn (ModelDecorationsChangedEvent, @TypeOf(ctx)) anyerror!void) !void {
        try self._onDidChangeDecorations.eventWithContext(ctx, callback);
    }

    /// Removable form of `onDidChangeDecorationsWithContext`.
    pub fn onDidChangeDecorationsWithContextId(self: *TextModel, ctx: anytype, callback: fn (ModelDecorationsChangedEvent, @TypeOf(ctx)) anyerror!void) !Emitter(ModelDecorationsChangedEvent).ListenerId {
        return try self._onDidChangeDecorations.listenWithContext(ctx, callback);
    }

    pub fn removeDidChangeDecorationsListener(self: *TextModel, id: Emitter(ModelDecorationsChangedEvent).ListenerId) void {
        self._onDidChangeDecorations.unlisten(id);
    }

    pub fn onDidChangeLanguage(self: *TextModel, ctx: anytype, callback: fn (ModelLanguageChangedEvent, @TypeOf(ctx)) anyerror!void) !void {
        try self._tokenizationTextModelPart.onDidChangeLanguage(ctx, callback);
    }

    pub fn listenDidChangeLanguage(self: *TextModel, ctx: anytype, callback: fn (ModelLanguageChangedEvent, @TypeOf(ctx)) anyerror!void) !usize {
        return self._tokenizationTextModelPart._onDidChangeLanguage.listen(ctx, callback);
    }
    pub fn removeDidChangeLanguageListener(self: *TextModel, id: usize) void {
        self._tokenizationTextModelPart._onDidChangeLanguage.unlisten(id);
    }

    pub fn onDidChangeLanguageConfiguration(self: *TextModel, ctx: anytype, callback: fn (ModelLanguageConfigurationChangedEvent, @TypeOf(ctx)) anyerror!void) !void {
        try self._tokenizationTextModelPart.onDidChangeLanguageConfiguration(ctx, callback);
    }

    pub fn listenDidChangeLanguageConfiguration(self: *TextModel, ctx: anytype, callback: fn (ModelLanguageConfigurationChangedEvent, @TypeOf(ctx)) anyerror!void) !usize {
        return self._tokenizationTextModelPart._onDidChangeLanguageConfiguration.listen(ctx, callback);
    }

    pub fn removeDidChangeLanguageConfigurationListener(self: *TextModel, id: usize) void {
        self._tokenizationTextModelPart._onDidChangeLanguageConfiguration.unlisten(id);
    }

    pub fn getBackgroundTokenizationState(self: *TextModel) BackgroundTokenizationState {
        return self._tokenizationTextModelPart.getBackgroundTokenizationState();
    }

    pub fn hasTokens(self: *TextModel) bool {
        return self._tokenizationTextModelPart.getHasTokens();
    }

    pub fn resetTokenization(self: *TextModel) void {
        self._tokenizationTextModelPart.resetTokenization();
        self._bracketPairs.markDirty();
    }

    pub fn forceTokenization(self: *TextModel, lineNumber: usize) void {
        // Bracket pairs react to the token-change event. Marking them dirty
        // unconditionally here made every frame (including scrolls with no
        // token change) rebuild/defer the bracket AST.
        self._tokenizationTextModelPart.forceTokenization(lineNumber);
    }

    pub fn tokenizeIfCheap(self: *TextModel, lineNumber: usize) void {
        self._tokenizationTextModelPart.tokenizeIfCheap(lineNumber);
    }

    pub fn hasAccurateTokensForLine(self: *TextModel, lineNumber: usize) bool {
        return self._tokenizationTextModelPart.hasAccurateTokensForLine(lineNumber);
    }

    pub fn isCheapToTokenize(self: *TextModel, lineNumber: usize) bool {
        return self._tokenizationTextModelPart.isCheapToTokenize(lineNumber);
    }

    pub fn getTokenTypeIfInsertingCharacter(self: *TextModel, lineNumber: usize, column: usize, character: []const u8) !StandardTokenType {
        return try self._tokenizationTextModelPart.getTokenTypeIfInsertingCharacter(lineNumber, column, character);
    }

    pub fn tokenizeLinesAt(self: *TextModel, lineNumber: usize, lines: []const []const u8) !?std.ArrayList(LineTokens) {
        return try self._tokenizationTextModelPart.tokenizeLinesAt(lineNumber, lines);
    }

    pub fn setSemanticTokens(self: *TextModel, tokens: ?[]SparseMultilineTokens, isComplete: bool) !void {
        try self._tokenizationTextModelPart.setSemanticTokens(tokens, isComplete);
    }

    pub fn hasCompleteSemanticTokens(self: *TextModel) bool {
        return self._tokenizationTextModelPart.hasCompleteSemanticTokens();
    }

    pub fn hasSomeSemanticTokens(self: *TextModel) bool {
        return self._tokenizationTextModelPart.hasSomeSemanticTokens();
    }

    pub fn setPartialSemanticTokens(self: *TextModel, range: Range, tokens: []SparseMultilineTokens) !void {
        try self._tokenizationTextModelPart.setPartialSemanticTokens(range, tokens);
    }

    pub fn _isDisposing(self: *const TextModel) bool {
        return self.__isDisposing;
    }

    pub fn onBeforeAttached(self: *TextModel) !*AttachedView {
        self._attachedEditorCount += 1;
        if (self._attachedEditorCount == 1) {
            self._tokenizationTextModelPart.handleDidChangeAttached();
            self._onDidChangeAttached.fire({}) catch {};
        }
        return try self._attachedViews.attachView();
    }

    pub fn onBeforeDetached(self: *TextModel, view: *AttachedView) !void {
        self._attachedEditorCount -|= 1;
        if (self._attachedEditorCount == 0) {
            self._tokenizationTextModelPart.handleDidChangeAttached();
            self._onDidChangeAttached.fire({}) catch {};
        }
        try self._attachedViews.detachView(view);
    }

    pub fn resolveOptions(textBuffer: *PieceTreeTextBuffer, options: TextModelCreationOptions) TextModelResolvedOptions {
        if (options.detectIndentation) {
            const guessedIndentation = guessIndentation(textBuffer, options.tabSize, options.insertSpaces) catch GuessedIndentation{
                .tabSize = options.tabSize,
                .insertSpaces = options.insertSpaces,
            };
            return TextModelResolvedOptions.init(
                guessedIndentation.tabSize,
                .{ .tabSize = 1 }, // TODO@Alex: guess indentSize independent of tabSize
                guessedIndentation.insertSpaces,
                options.defaultEOL,
                options.trimAutoWhitespace,
                options.bracketPairColorizationOptions,
            );
        }

        return TextModelResolvedOptions.init(
            options.tabSize,
            options.indentSize,
            options.insertSpaces,
            options.defaultEOL,
            options.trimAutoWhitespace,
            options.bracketPairColorizationOptions,
        );
    }

    pub fn onWillDispose(self: *TextModel, callback: fn () void) !void {
        try self._onWillDispose.event(callback);
    }

    /// Context-bearing counterpart of upstream `onWillDispose: Event<void>`
    /// for listeners that must unsubscribe when their editor detaches.
    pub fn listenWillDispose(self: *TextModel, context: anytype, comptime callback: fn (e: void, ctx: @TypeOf(context)) anyerror!void) !usize {
        return self._onWillDispose.listen(context, callback);
    }

    pub fn unlistenWillDispose(self: *TextModel, id: usize) void {
        self._onWillDispose.unlisten(id);
    }

    pub fn onDidChangeOptions(self: *TextModel, callback: fn (ModelOptionsChangedEvent) void) !void {
        try self._onDidChangeOptions.event(callback);
    }

    pub fn listenDidChangeOptions(self: *TextModel, context: anytype, callback: fn (ModelOptionsChangedEvent, @TypeOf(context)) anyerror!void) !usize {
        return self._onDidChangeOptions.listen(context, callback);
    }

    pub fn removeDidChangeOptionsListener(self: *TextModel, id: usize) void {
        self._onDidChangeOptions.unlisten(id);
    }

    pub fn onDidChangeAttached(self: *TextModel, callback: fn () void) !void {
        try self._onDidChangeAttached.event(callback);
    }

    pub fn onDidChangeInjectedText(self: *TextModel, callback: fn (ModelInjectedTextChangedEvent) void) !void {
        try self._onDidChangeInjectedText.event(callback);
    }

    pub fn listenDidChangeInjectedText(self: *TextModel, context: anytype, callback: fn (ModelInjectedTextChangedEvent, @TypeOf(context)) anyerror!void) !usize {
        return self._onDidChangeInjectedText.listen(context, callback);
    }

    pub fn removeDidChangeInjectedTextListener(self: *TextModel, id: usize) void {
        self._onDidChangeInjectedText.unlisten(id);
    }

    pub fn onDidChangeLineHeight(self: *TextModel, callback: fn (ModelLineHeightChangedEvent) void) !void {
        try self._onDidChangeLineHeight.event(callback);
    }

    /// Each projection must consume the raw change while its post-edit
    /// coordinates refer to this buffer. The public emitter may merge edits.
    pub fn registerViewModel(self: *TextModel, context: anytype, comptime callback: fn (InternalModelContentChangeEvent, @TypeOf(context)) anyerror!void) !@import("../../../base/common/event.zig").SignalSubscription {
        return self._viewModels.listenDisposable(context, callback);
    }

    pub fn onDidChangeContent(self: *TextModel, callback: fn (ModelContentChangedEvent) void) !void {
        try self._eventEmitter.slowEvent({}, struct {
            fn cb(evt: InternalModelContentChangeEvent, ctx: void) anyerror!void {
                _ = ctx;
                callback(evt.contentChangedEvent);
            }
        }.cb);
    }

    pub fn onDidChangeContentWithContext(self: *TextModel, context: anytype, callback: fn (InternalModelContentChangeEvent, @TypeOf(context)) anyerror!void) !void {
        try self._eventEmitter.slowEvent(context, callback);
    }

    /// Removable form of `onDidChangeContentWithContext`. The returned id must
    /// be passed to `removeDidChangeContentListener` before `context` dies.
    pub fn onDidChangeContentWithContextId(self: *TextModel, context: anytype, callback: fn (InternalModelContentChangeEvent, @TypeOf(context)) anyerror!void) !Emitter(InternalModelContentChangeEvent).ListenerId {
        return try self._eventEmitter.slowEventId(context, callback);
    }

    pub fn removeDidChangeContentListener(self: *TextModel, id: Emitter(InternalModelContentChangeEvent).ListenerId) void {
        self._eventEmitter.unlistenSlow(id);
    }

    pub fn clockIo(self: *const TextModel) Io {
        return self.window_io orelse self.io;
    }

    pub fn init(allocator: Allocator, io: Io, source: *Io.Reader, languageId: []const u8, creationOptions: TextModelCreationOptions, associatedResource: ?Uri, undoRedoService: *UndoRedoService, languageService: *LanguageService, languageConfigurationService: *LanguageConfigurationService) !*TextModel {
        MODEL_ID += 1;
        var buffer = try createTextBuffer(allocator, source, creationOptions.defaultEOL);
        // Resolve the options (which may scan the buffer for indentation and
        // populate its caches) before the buffer is copied into the model.
        const resolvedOptions = resolveOptions(&buffer, creationOptions);
        const bufferLineCount = buffer.getLineCount();
        const bufferTextLength = buffer.getValueLengthInRange(Range.init(1, 1, bufferLineCount, buffer.getLineLength(bufferLineCount) + 1), .TextDefined);

        var tooLargeForTokenization = false;
        var tooLargeForHeapOperation = false;

        // !!! Make a decision in the ctor and permanently respect this decision !!!
        // If a model is too large at construction time, it will never get tokenized,
        // under no circumstances.
        if (creationOptions.largeFileOptimizations) {
            tooLargeForTokenization = ((bufferTextLength > LARGE_FILE_SIZE_THRESHOLD) or (bufferLineCount > LARGE_FILE_LINE_COUNT_THRESHOLD));
            tooLargeForHeapOperation = bufferTextLength > LARGE_FILE_HEAP_OPERATION_THRESHOLD;
        } else {
            tooLargeForTokenization = false;
            tooLargeForHeapOperation = false;
        }

        languageService.requestRichLanguageFeatures(languageId);
        const attachedViews = AttachedViews.init(allocator);

        const model = try allocator.create(TextModel);
        // `TokenizationTextModelPart.init` needs a usable buffer allocator, and
        // struct literal field evaluation order is not source order.
        model._buffer = buffer;
        model.* = TextModel{
            .io = io,
            .id = try fmt.allocPrint(allocator, "$model{d}", .{MODEL_ID}),
            .isForSimpleWidget = creationOptions.isForSimpleWidget,
            ._associatedResource = if (associatedResource) |url| url else .{
                .scheme = "inmemory",
                .user = null,
                .password = null,
                .host = .{ .raw = "model" },
                .port = null,
                .path = .{ .raw = try fmt.allocPrint(allocator, "/{d}", .{MODEL_ID}) },
                .query = null,
                .fragment = null,
            },
            ._attachedEditorCount = 0,
            ._buffer = buffer,
            ._options = resolvedOptions,
            ._isTooLargeForSyncing = bufferTextLength > MODEL_SYNC_LIMIT,
            ._isTooLargeForTokenization = tooLargeForTokenization,
            ._isTooLargeForHeapOperation = tooLargeForHeapOperation,
            ._versionId = 1,
            ._alternativeVersionId = 1,
            ._initialUndoRedoSnapshot = null,
            .__isDisposing = false,

            ._instanceId = strings.singleLetterHash(MODEL_ID),
            ._lastDecorationId = 0,
            ._deltaDecorationCallCnt = 0,
            ._decorations = std.AutoHashMap(u64, *IntervalNode).init(allocator),
            ._decorationsTree = DecorationsTrees.init(allocator),
            ._decorationProvider = ColorizedBracketPairsDecorationProvider.init(allocator, model),
            ._bracketPairs = BracketPairsTextModelPart.init(allocator, model, languageConfigurationService),
            ._guides = GuidesTextModelPart.init(model, languageService),
            ._commandManager = EditStack.init(model, undoRedoService),
            ._isUndoing = false,
            ._isRedoing = false,
            ._trimAutoWhitespaceLines = null,

            ._undoRedoService = undoRedoService,

            ._onWillDispose = Emitter(void).init(allocator),
            ._onDidChangeDecorations = DidChangeDecorationsEmitter.init(allocator, model, struct {
                fn handle(m: *anyopaque, affectedInjectedTextLines: ?Set(usize), affectedLineHeights: ?SetWithKey(LineHeightChangingDecoration)) !void {
                    const m1: *TextModel = @ptrCast(@alignCast(m));
                    try m1.handleBeforeFireDecorationsChangedEvent(affectedInjectedTextLines, affectedLineHeights);
                }
            }.handle),
            ._onDidChangeOptions = Emitter(ModelOptionsChangedEvent).init(allocator),
            ._onDidChangeAttached = Emitter(void).init(allocator),
            ._onDidChangeInjectedText = Emitter(ModelInjectedTextChangedEvent).init(allocator),
            ._onDidChangeLineHeight = Emitter(ModelLineHeightChangedEvent).init(allocator),
            ._viewModels = Emitter(InternalModelContentChangeEvent).init(allocator),
            ._eventEmitter = DidChangeContentEmitter.init(allocator),
            ._tokenizationTextModelPart = TokenizationTextModelPart.init(model, languageId, languageService, languageConfigurationService.interface()),
            ._attachedViews = attachedViews,
            ._languageService = languageService,
        };
        model._tokenizationTextModelPart.registerCallbacks(&model._attachedViews);
        model._languageService.onDidChangeLanguageConfiguration.event(model, struct {
            fn cb(e: LanguageConfigurationServiceChangeEvent, m: *TextModel) !void {
                m._bracketPairs.handleLanguageConfigurationServiceChange(e);
                m._tokenizationTextModelPart.handleLanguageConfigurationServiceChange(e);
            }
        }.cb) catch {};
        // Upstream event chain: bracket tree change -> colorization provider
        // change -> model decorations changed (the view invalidates its
        // resolved decorations and repaints with the new colors).
        model._bracketPairs.onDidChangeWithContext(&model._decorationProvider, struct {
            fn cb(_: void, provider: *ColorizedBracketPairsDecorationProvider) !void {
                provider.handleDidChange();
            }
        }.cb) catch {};
        model._decorationProvider.onDidChangeWithContext(model, struct {
            fn cb(_: void, m: *TextModel) !void {
                m._onDidChangeDecorations.fire();
            }
        }.cb) catch {};
        return model;
    }

    pub fn deinit(self: *TextModel) void {
        self.__isDisposing = true;
        self._onWillDispose.fire({}) catch {};
        const allocator = self._buffer.getAllocator();
        if (self._trimAutoWhitespaceLines) |*lines| lines.deinit(allocator);
        self._buffer.deinit();
        self._decorationsTree.deinit();
        self._decorations.deinit();
        if (self._initialUndoRedoSnapshot) |*snapshot| {
            snapshot.deinit();
        }
        allocator.free(self.id);
        switch (self._associatedResource.path) {
            .raw => |raw| allocator.free(raw),
            .percent_encoded => |percent_encoded| allocator.free(percent_encoded),
        }
        self._onWillDispose.deinit();
        self._onDidChangeDecorations.deinit();
        self._onDidChangeOptions.deinit();
        self._onDidChangeAttached.deinit();
        self._onDidChangeInjectedText.deinit();
        self._onDidChangeLineHeight.deinit();
        self._viewModels.deinit();
        self._eventEmitter.deinit();
        self._tokenizationTextModelPart.deinit();
        self._bracketPairs.deinit();
        self._guides.dispose();
        self._decorationProvider.deinit();
        self._attachedViews.deinit();
    }

    pub fn _hasListeners(self: *const TextModel) bool {
        return (self._onWillDispose.hasListeners() or self._onDidChangeDecorations.hasListeners() or self._tokenizationTextModelPart._hasListeners() or self._onDidChangeOptions.hasListeners() or self._onDidChangeAttached.hasListeners() or self._onDidChangeInjectedText.hasListeners() or self._onDidChangeLineHeight.hasListeners() or self._viewModels.hasListeners() or self._eventEmitter.hasListeners());
    }

    pub fn equalsTextBuffer(self: *const TextModel, other: *const PieceTreeTextBuffer) !bool {
        return try self._buffer.equals(other);
    }

    pub fn getTextBuffer(self: *const TextModel) PieceTreeTextBuffer {
        return self._buffer;
    }

    pub fn getOptions(self: *const TextModel) TextModelResolvedOptions {
        return self._options;
    }

    pub fn updateOptions(self: *TextModel, _newOpts: TextModelUpdateOptions) void {
        var newOpts = self._options;
        if (_newOpts.tabSize) |tabSize| {
            newOpts.tabSize = tabSize;
        }
        if (_newOpts.indentSize) |indentSize| {
            newOpts._indentSizeIsTabSize = indentSize == .tabSize;
            newOpts.indentSize = switch (indentSize) {
                .number => |n| n,
                .tabSize => newOpts.tabSize,
            };
        }
        if (_newOpts.insertSpaces) |insertSpaces| {
            newOpts.insertSpaces = insertSpaces;
        }
        if (_newOpts.trimAutoWhitespace) |trimAutoWhitespace| {
            newOpts.trimAutoWhitespace = trimAutoWhitespace;
        }
        if (_newOpts.bracketColorizationOptions) |bracketColorizationOptions| {
            newOpts.bracketPairColorizationOptions = bracketColorizationOptions;
        }

        if (self._options.equals(newOpts)) {
            return;
        }

        const e = self._options.createChangeEvent(newOpts);
        self._options = newOpts;

        self._bracketPairs.handleDidChangeOptions();
        self._onDidChangeOptions.fire(e) catch {};
    }

    pub fn detectIndentation(self: *TextModel, defaultInsertSpaces: bool, defaultTabSize: usize) void {
        const indentation = guessIndentation(&self._buffer, defaultTabSize, defaultInsertSpaces) catch return;
        self.updateOptions(TextModelUpdateOptions{
            .insertSpaces = indentation.insertSpaces,
            .tabSize = indentation.tabSize,
            .indentSize = .{ .number = @intCast(indentation.tabSize) }, // TODO@Alex: guess indentSize independent of tabSize
            .trimAutoWhitespace = null,
            .bracketColorizationOptions = null,
        });
    }

    pub fn normalizeIndentation(self: *TextModel, str: []const u8) []const u8 {
        return normalizeIndentation(str, self._options.indentSize, self._options.insertSpaces);
    }

    pub fn isAttachedToEditor(self: *const TextModel) bool {
        return self._attachedEditorCount > 0;
    }

    pub fn getAttachedEditorCount(self: *const TextModel) usize {
        return self._attachedEditorCount;
    }

    pub fn drainBackgroundTokenization(self: *TextModel) bool {
        return self._tokenizationTextModelPart.drainBackgroundTokenization();
    }

    /// Main-loop tick for the ported default background tokenizer.
    pub fn pollBackgroundTokenization(self: *TextModel) bool {
        return self._tokenizationTextModelPart.pollBackgroundTokenization();
    }

    pub fn backgroundTokenizationPending(self: *TextModel) bool {
        return self._tokenizationTextModelPart.backgroundTokenizationPending();
    }

    pub fn isTooLargeForSyncing(self: *const TextModel) bool {
        return self._isTooLargeForSyncing;
    }

    /// Port of `shouldSynchronizeModel` from
    /// `src/vs/editor/common/model.ts`.
    pub fn shouldSynchronizeModel(self: *const TextModel) bool {
        return !self._isTooLargeForSyncing and !self.isForSimpleWidget;
    }

    pub fn isTooLargeForTokenization(self: *const TextModel) bool {
        return self._isTooLargeForTokenization;
    }

    pub fn isTooLargeForHeapOperation(self: *const TextModel) bool {
        return self._isTooLargeForHeapOperation;
    }

    pub fn isDominatedByLongLines(self: *const TextModel) bool {
        if (self.isTooLargeForTokenization()) {
            // Cannot word wrap huge files anyways, so it doesn't really matter
            return false;
        }
        var smallLineCharCount: usize = 0;
        var longLineCharCount: usize = 0;

        const lineCount = self._buffer.getLineCount();
        for (1..lineCount + 1) |lineNumber| {
            const lineLength = self._buffer.getLineLength(lineNumber);
            if (lineLength >= LONG_LINE_BOUNDARY) {
                longLineCharCount += lineLength;
            } else {
                smallLineCharCount += lineLength;
            }
        }

        return (longLineCharCount > smallLineCharCount);
    }

    pub fn uri(self: *const TextModel) Uri {
        return self._associatedResource;
    }

    pub fn getVersionId(self: *const TextModel) u32 {
        return self._versionId;
    }

    pub fn mightContainRTL(self: *const TextModel) bool {
        return self._buffer.getMightContainRTL();
    }

    pub fn mightContainUnusualLineTerminators(self: *const TextModel) bool {
        return self._buffer.getMightContainUnusualLineTerminators();
    }

    pub fn removeUnusualLineTerminators(self: *TextModel, selections: ?[]Selection) !void {
        var matches = try self.findMatches(strings.UNUSUAL_LINE_TERMINATORS, null, true, false, null, false, std.math.maxInt(usize));
        defer matches.deinit(self.getAllocator());

        self._buffer.resetMightContainUnusualLineTerminators();

        var editOperations: ArrayList(IdentifiedSingleEditOperation) = .empty;
        defer editOperations.deinit(self.getAllocator());
        for (matches.items) |match| {
            try editOperations.append(self.getAllocator(), IdentifiedSingleEditOperation.init(match.range, null));
        }
        _ = try self.pushEditOperations(selections, editOperations.items, null, null);
    }

    pub fn mightContainNonBasicASCII(self: *const TextModel) bool {
        return self._buffer.getMightContainNonBasicASCII();
    }

    pub fn getAlternativeVersionId(self: *const TextModel) u32 {
        return self._alternativeVersionId;
    }

    pub fn getUndoRedoService(self: *const TextModel) *UndoRedoService {
        return self._undoRedoService;
    }

    /// Capture the stack before a producer installs an explicit undo element.
    /// The model/stack own this snapshot rather than the workspace edit task.
    pub fn ensureInitialUndoRedoSnapshot(self: *TextModel) !void {
        if (self._initialUndoRedoSnapshot == null) self._initialUndoRedoSnapshot = try self._undoRedoService.createSnapshot(self.uri());
    }

    pub fn getInitialUndoRedoSnapshot(self: *const TextModel) ?ResourceEditStackSnapshot {
        return self._initialUndoRedoSnapshot;
    }

    pub fn getOffsetAt(self: *const TextModel, rawPosition: Position) usize {
        const position = self._validatePosition(rawPosition.lineNumber, rawPosition.column, StringOffsetValidationType.Relaxed);
        return self._buffer.getOffsetAt(position.lineNumber, position.column);
    }

    pub fn getPositionAt(self: *const TextModel, rawOffset: usize) Position {
        const offset = utils.clamp(rawOffset, 0, self._buffer.getLength());
        return self._buffer.getPositionAt(offset);
    }

    fn _increaseVersionId(self: *TextModel) void {
        self._versionId += 1;
        self._alternativeVersionId = self._versionId;
    }

    pub fn _overwriteVersionId(self: *TextModel, versionId: u32) void {
        self._versionId = versionId;
    }

    pub fn _overwriteAlternativeVersionId(self: *TextModel, versionId: u32) void {
        self._alternativeVersionId = versionId;
    }

    pub fn _overwriteInitialUndoRedoSnapshot(self: *TextModel, snapshot: ResourceEditStackSnapshot) void {
        self._initialUndoRedoSnapshot = snapshot;
    }

    pub fn getValue(self: *TextModel, eol: ?EndOfLinePreference, preserveBOM: bool) !String {
        if (self.isTooLargeForHeapOperation()) {
            return error.OperationWouldExceedHeapMemoryLimits;
        }

        const fullModelRange = self.getFullModelRange();
        var fullModelValue = try self.getValueInRange(fullModelRange, eol);

        if (preserveBOM) {
            const bom = self._buffer.getBOM();
            if (bom.len > 0) {
                errdefer fullModelValue.deinit();
                var with_bom = try std.ArrayList(u8).initCapacity(self.getAllocator(), bom.len + fullModelValue.items.len);
                with_bom.appendSliceAssumeCapacity(bom);
                with_bom.appendSliceAssumeCapacity(fullModelValue.items);
                fullModelValue.deinit();
                return String.initOwned(self.getAllocator(), with_bom);
            }
        }

        return fullModelValue;
    }

    pub fn createSnapshot(self: *TextModel, preserveBOM: bool) !TextModelSnapshot {
        return TextModelSnapshot.init(try self._buffer.createSnapshot(preserveBOM));
    }

    pub fn getValueLength(self: *TextModel, eol: ?EndOfLinePreference, preserveBOM: bool) usize {
        const fullModelRange = self.getFullModelRange();
        const fullModelValue = self.getValueLengthInRange(fullModelRange, eol);

        if (preserveBOM) {
            return self._buffer.getBOM().len + fullModelValue;
        }

        return fullModelValue;
    }

    pub fn getValueInRange(self: *TextModel, rawRange: Range, eol: ?EndOfLinePreference) !String {
        return try self._buffer.getValueInRange(self.validateRange(rawRange), eol orelse EndOfLinePreference.TextDefined);
    }

    pub fn getValueLengthInRange(self: *TextModel, rawRange: Range, eol: ?EndOfLinePreference) usize {
        return self._buffer.getValueLengthInRange(self.validateRange(rawRange), eol orelse EndOfLinePreference.TextDefined);
    }

    pub fn getCharacterCountInRange(self: *TextModel, rawRange: Range, eol: ?EndOfLinePreference) usize {
        return self._buffer.getCharacterCountInRange(self.validateRange(rawRange), eol orelse EndOfLinePreference.TextDefined) catch 0;
    }

    pub fn getLineCount(self: *const TextModel) usize {
        return self._buffer.getLineCount();
    }

    pub fn getLineContent(self: *TextModel, lineNumber: usize) !String {
        if (lineNumber < 1 or lineNumber > self.getLineCount()) {
            return error.IllegalValueForLineNumber;
        }

        return self._buffer.getLineContent(lineNumber);
    }

    pub fn getLineLength(self: *const TextModel, lineNumber: usize) usize {
        if (lineNumber < 1 or lineNumber > self.getLineCount()) {
            unreachable;
            // return error.IllegalValueForLineNumber;
        }

        return self._buffer.getLineLength(lineNumber);
    }

    pub fn getLinesContent(self: *const TextModel) !ArrayList(String) {
        if (self.isTooLargeForHeapOperation()) {
            return error.OperationWouldExceedHeapMemoryLimits;
        }

        return self._buffer.getLinesContent();
    }

    pub fn getEOL(self: *const TextModel) EOL {
        return self._buffer.getEOL();
    }

    pub fn getLineMinColumn(self: *const TextModel, lineNumber: usize) usize {
        _ = self;
        _ = lineNumber;
        return 1;
    }

    pub fn getLineMaxColumn(self: *const TextModel, lineNumber: usize) usize {
        if (lineNumber < 1 or lineNumber > self.getLineCount()) {
            unreachable;
        }
        return self._buffer.getLineLength(lineNumber) + 1; // add 1 for the line break
    }

    pub fn getLineFirstNonWhitespaceColumn(self: *const TextModel, lineNumber: usize) !usize {
        if (lineNumber < 1 or lineNumber > self.getLineCount()) {
            unreachable;
        }
        return try @constCast(&self._buffer).getLineFirstNonWhitespaceColumn(lineNumber);
    }

    pub fn getLineLastNonWhitespaceColumn(self: *const TextModel, lineNumber: usize) !usize {
        if (lineNumber < 1 or lineNumber > self.getLineCount()) {
            unreachable;
        }
        return try @constCast(&self._buffer).getLineLastNonWhitespaceColumn(lineNumber);
    }

    // Validates `range` is within buffer bounds, but allows it to sit in between surrogate pairs, etc.
    // Will try to not allocate if possible.
    pub fn _validateRangeRelaxedNoAllocations(self: *TextModel, range: Range) Range {
        const linesCount = self._buffer.getLineCount();

        const initialStartLineNumber = range.startLineNumber;
        const initialStartColumn = range.startColumn;
        var startLineNumber = if (initialStartLineNumber > 0) initialStartLineNumber else 1;
        var startColumn = if (initialStartColumn > 0) initialStartColumn else 1;

        if (startLineNumber < 1) {
            startLineNumber = 1;
            startColumn = 1;
        } else if (startLineNumber > linesCount) {
            startLineNumber = linesCount;
            startColumn = self.getLineMaxColumn(startLineNumber);
        } else {
            if (startColumn <= 1) {
                startColumn = 1;
            } else {
                const maxColumn = self.getLineMaxColumn(startLineNumber);
                if (startColumn >= maxColumn) {
                    startColumn = maxColumn;
                }
            }
        }

        const initialEndLineNumber = range.endLineNumber;
        const initialEndColumn = range.endColumn;
        var endLineNumber = if (initialEndLineNumber > 0) initialEndLineNumber else 1;
        var endColumn = if (initialEndColumn > 0) initialEndColumn else 1;

        if (endLineNumber < 1) {
            endLineNumber = 1;
            endColumn = 1;
        } else if (endLineNumber > linesCount) {
            endLineNumber = linesCount;
            endColumn = self.getLineMaxColumn(endLineNumber);
        } else {
            if (endColumn <= 1) {
                endColumn = 1;
            } else {
                const maxColumn = self.getLineMaxColumn(endLineNumber);
                if (endColumn >= maxColumn) {
                    endColumn = maxColumn;
                }
            }
        }

        if (initialStartLineNumber == startLineNumber and initialStartColumn == startColumn and initialEndLineNumber == endLineNumber and initialEndColumn == endColumn and range.startLineNumber == startLineNumber and range.startColumn == startColumn and range.endLineNumber == endLineNumber and range.endColumn == endColumn) {
            return range;
        }

        return Range.init(startLineNumber, startColumn, endLineNumber, endColumn);
    }

    fn _isValidPosition(self: *const TextModel, lineNumber: usize, column: usize, validationType: StringOffsetValidationType) bool {
        if (lineNumber < 1 or column < 1) {
            return false;
        }

        const lineCount = self._buffer.getLineCount();
        if (lineNumber > lineCount) {
            return false;
        }

        if (column == 1) {
            return true;
        }

        const maxColumn = self.getLineMaxColumn(lineNumber);
        if (column > maxColumn) {
            return false;
        }

        if (validationType == StringOffsetValidationType.Strict and self.mightContainNonBasicASCII()) {
            // !!At this point, column > 1
            const rangeBefore = self._buffer.getLineCodepointRange(lineNumber, column - 2);
            return rangeBefore[1] < column;
        }

        return true;
    }

    fn _validatePosition(self: *const TextModel, lineNumber: usize, column: usize, validationType: StringOffsetValidationType) Position {
        const lineCount = self._buffer.getLineCount();

        if (lineNumber < 1) {
            return Position.init(1, 1);
        }

        if (lineNumber > lineCount) {
            return Position.init(lineCount, self.getLineMaxColumn(lineCount));
        }

        if (column <= 1) {
            return Position.init(lineNumber, 1);
        }

        const maxColumn = self.getLineMaxColumn(lineNumber);
        if (column >= maxColumn) {
            return Position.init(lineNumber, maxColumn);
        }

        if (validationType == StringOffsetValidationType.Strict) {
            // If the position would end up in the middle of a high-low surrogate pair,
            // we move it to before the pair
            // !!At this point, column > 1
            const range = self._buffer.getLineCodepointRange(lineNumber, column - 1);
            return Position.init(lineNumber, range[0] + 1);
        }

        return Position.init(lineNumber, column);
    }

    pub fn validatePosition(self: *TextModel, position: Position) Position {
        const validationType = StringOffsetValidationType.Strict;

        // most likely case
        if (self._isValidPosition(position.lineNumber, position.column, validationType)) {
            return position;
        }

        return self._validatePosition(position.lineNumber, position.column, validationType);
    }

    pub fn isValidRange(self: *TextModel, range: Range) bool {
        return self._isValidRange(range, StringOffsetValidationType.Strict);
    }

    fn _isValidRange(self: *TextModel, range: Range, validationType: StringOffsetValidationType) bool {
        const startLineNumber = range.startLineNumber;
        const startColumn = range.startColumn;
        const endLineNumber = range.endLineNumber;
        const endColumn = range.endColumn;

        if (!self._isValidPosition(startLineNumber, startColumn, validationType)) {
            return false;
        }
        if (!self._isValidPosition(endLineNumber, endColumn, validationType)) {
            return false;
        }

        return true;
    }

    pub fn validateRange(self: *TextModel, _range: Range) Range {
        const validationType = StringOffsetValidationType.Strict;

        // Avoid object allocation and cover most likely case
        if (self._isValidRange(_range, validationType)) {
            return _range;
        }

        const start = self._validatePosition(_range.startLineNumber, _range.startColumn, StringOffsetValidationType.Relaxed);
        const end = self._validatePosition(_range.endLineNumber, _range.endColumn, StringOffsetValidationType.Relaxed);

        const startLineNumber = start.lineNumber;
        const startColumn = start.column;
        const endLineNumber = end.lineNumber;
        const endColumn = end.column;

        if (validationType == StringOffsetValidationType.Strict) {
            // UTF-8 adaptation of upstream's surrogate-pair check: expand only
            // the endpoints that are inside a code point, and leave already
            // valid endpoints untouched.
            const start_offset = startColumn - 1;
            const end_offset = endColumn - 1;
            const startCodepointRange = self._buffer.getLineCodepointRange(startLineNumber, start_offset);
            const endCodepointRange = self._buffer.getLineCodepointRange(endLineNumber, end_offset);
            const start_inside = startCodepointRange[0] != start_offset;
            const end_inside = endCodepointRange[0] != end_offset;

            if (!start_inside and !end_inside) {
                return Range.init(startLineNumber, startColumn, endLineNumber, endColumn);
            }

            if (startLineNumber == endLineNumber and startColumn == endColumn) {
                // Do not expand a collapsed range, simply move it to a valid location.
                return Range.init(startLineNumber, startCodepointRange[0] + 1, endLineNumber, endCodepointRange[0] + 1);
            }

            return Range.init(
                startLineNumber,
                if (start_inside) startCodepointRange[0] + 1 else startColumn,
                endLineNumber,
                if (end_inside) endCodepointRange[1] + 1 else endColumn,
            );
        }

        return Range.init(startLineNumber, startColumn, endLineNumber, endColumn);
    }

    pub fn modifyPosition(self: *TextModel, rawPosition: Position, offset: usize) Position {
        const candidate = self.getOffsetAt(rawPosition) + offset;
        return self.getPositionAt(candidate);
    }

    pub fn getFullModelRange(self: *TextModel) Range {
        const lineCount = self.getLineCount();
        return Range.init(1, 1, lineCount, self.getLineMaxColumn(lineCount));
    }

    pub fn findMatchesLineByLine(self: *TextModel, searchRange: Range, searchData: SearchData, captureMatches: bool, limitResultCount: usize) !std.ArrayList(FindMatch) {
        return self._buffer.findMatchesLineByLine(searchRange, searchData, captureMatches, limitResultCount);
    }

    pub fn findMatches(self: *TextModel, searchString: []const u8, rawSearchScope: ?[]Range, isRegex: bool, matchCase: bool, wordSeparators: ?[]u8, captureMatches: bool, limitResultCount: usize) !std.ArrayList(FindMatch) {
        const allocator = self.getAllocator();
        if (rawSearchScope == null or rawSearchScope.?.len == 0) {
            const full_range = self.getFullModelRange();
            if (!isRegex and !strings.containsLF(searchString)) {
                var searchParams = SearchParams.init(searchString, isRegex, matchCase, wordSeparators);
                const search_data = (try searchParams.parseSearchRequest(allocator)) orelse return .empty;
                defer search_data.regex.deinit();
                return try self.findMatchesLineByLine(full_range, search_data, captureMatches, limitResultCount);
            }
            const searchParams = SearchParams.init(searchString, isRegex, matchCase, wordSeparators);
            return try TextModelSearch.findMatches(self, searchParams, full_range, captureMatches, limitResultCount);
        }

        var searchRanges = try std.ArrayList(Range).initCapacity(allocator, rawSearchScope.?.len);
        defer searchRanges.deinit(allocator);

        for (rawSearchScope.?) |rawSearchRange| {
            searchRanges.appendAssumeCapacity(self.validateRange(rawSearchRange));
        }

        if (searchRanges.items.len > 1) {
            std.sort.heap(Range, searchRanges.items, {}, struct {
                fn lessThan(_: void, d1: Range, d2: Range) bool {
                    return d1.lessThan(&d2);
                }
            }.lessThan);
        }

        var uniqueSearchRanges = try std.ArrayList(Range).initCapacity(allocator, searchRanges.items.len);
        defer uniqueSearchRanges.deinit(allocator);

        for (searchRanges.items) |searchRange| {
            if (uniqueSearchRanges.items.len > 0) {
                const lastUnique = &uniqueSearchRanges.items[uniqueSearchRanges.items.len - 1];
                if (Rg.areIntersecting(lastUnique, &searchRange)) {
                    lastUnique.* = lastUnique.plusRange(&searchRange);
                    continue;
                }
            }

            uniqueSearchRanges.appendAssumeCapacity(searchRange);
        }

        if (uniqueSearchRanges.items.len == 1) {
            const searchRange = uniqueSearchRanges.items[0];
            if (!isRegex and !strings.containsLF(searchString)) {
                var searchParams = SearchParams.init(searchString, isRegex, matchCase, wordSeparators);
                const search_data = (try searchParams.parseSearchRequest(allocator)) orelse return .empty;
                defer search_data.regex.deinit();
                return try self.findMatchesLineByLine(searchRange, search_data, captureMatches, limitResultCount);
            }
            const searchParams = SearchParams.init(searchString, isRegex, matchCase, wordSeparators);
            return try TextModelSearch.findMatches(self, searchParams, searchRange, captureMatches, limitResultCount);
        }

        var result: std.ArrayList(FindMatch) = .empty;
        errdefer FindMatch.freeList(&result, allocator);
        if (!isRegex and !strings.containsLF(searchString)) {
            // not regex, not multi line
            var searchParams = SearchParams.init(searchString, isRegex, matchCase, wordSeparators);
            const search_data = (try searchParams.parseSearchRequest(allocator)) orelse return result;
            defer search_data.regex.deinit();

            for (uniqueSearchRanges.items) |searchRange| {
                // FIXME: limitResultCount seems wrong here
                var tmp = try self.findMatchesLineByLine(searchRange, search_data, captureMatches, limitResultCount);
                defer FindMatch.freeList(&tmp, allocator);
                try result.appendSlice(allocator, tmp.items);
                tmp.clearRetainingCapacity();
            }
        } else {
            for (uniqueSearchRanges.items) |searchRange| {
                const searchParams = SearchParams.init(searchString, isRegex, matchCase, wordSeparators);
                // FIXME: limitResultCount seems wrong here
                var tmp = try TextModelSearch.findMatches(self, searchParams, searchRange, captureMatches, limitResultCount);
                defer FindMatch.freeList(&tmp, allocator);
                try result.appendSlice(allocator, tmp.items);
                tmp.clearRetainingCapacity();
            }
        }

        return result;
    }

    pub fn findNextMatch(self: *TextModel, searchString: []const u8, rawSearchStart: Position, isRegex: bool, matchCase: bool, wordSeparators: ?[]u8, captureMatches: bool) !?FindMatch {
        const searchStart = self.validatePosition(rawSearchStart);

        if (!isRegex and !strings.containsLF(searchString)) {
            var searchParams = SearchParams.init(searchString, isRegex, matchCase, wordSeparators);
            if (try searchParams.parseSearchRequest(self.getAllocator())) |searchData| {
                defer searchData.regex.deinit();

                const lineCount = self.getLineCount();
                const searchRange = Range.init(searchStart.lineNumber, searchStart.column, lineCount, self.getLineMaxColumn(lineCount));
                var ret = try self.findMatchesLineByLine(searchRange, searchData, captureMatches, 1);
                defer ret.deinit(self.getAllocator());
                if (ret.items.len > 0) {
                    return ret.items[0];
                }

                const searchRange2 = Range.init(1, 1, searchStart.lineNumber, self.getLineMaxColumn(searchStart.lineNumber));
                var ret2 = try self.findMatchesLineByLine(searchRange2, searchData, captureMatches, 1);
                defer ret2.deinit(self.getAllocator());

                if (ret2.items.len > 0) {
                    return ret2.items[0];
                }

                // Upstream returns null after both line-by-line scans; regex
                // sources are the only path that reaches the multiline search.
                return null;
            } else {
                return null;
            }
        }

        return try TextModelSearch.findNextMatch(self, SearchParams.init(searchString, isRegex, matchCase, wordSeparators), searchStart, captureMatches);
    }

    pub fn findPreviousMatch(self: *TextModel, searchString: []const u8, rawSearchStart: Position, isRegex: bool, matchCase: bool, wordSeparators: ?[]u8, captureMatches: bool) !?FindMatch {
        const searchStart = self.validatePosition(rawSearchStart);
        return try TextModelSearch.findPreviousMatch(self, SearchParams.init(searchString, isRegex, matchCase, wordSeparators), searchStart, captureMatches);
    }

    pub fn pushStackElement(self: *TextModel) void {
        self._commandManager.pushStackElement();
    }

    /// Replaces the recorded redo selection of the latest undo group.
    pub fn setLastUndoRedoSelection(self: *TextModel, selections: []const Selection) void {
        self._commandManager.setLastAfterCursorState(selections) catch {};
    }

    pub fn popStackElement(self: *TextModel) void {
        self._commandManager.popStackElement();
    }

    /// Drops the undo/redo history. Upstream does this from
    /// `_setValueFromTextBuffer` when a snapshot replaces the buffer.
    pub fn clearUndoRedo(self: *TextModel) void {
        self._commandManager.clear();
    }

    pub fn pushEOL(self: *TextModel, eol: EOL) !void {
        try self.pushEOLWithGroup(eol, null);
    }

    pub fn pushEOLWithGroup(self: *TextModel, eol: EOL, group: ?*UndoRedoGroup) !void {
        const currentEOL = self.getEOL();
        if (currentEOL == eol) {
            return;
        }
        self._onDidChangeDecorations.beginDeferredEmit();
        self._eventEmitter.beginDeferredEmit();
        // LIFO defers: declare decorations first so the content event fires
        // before decorations, matching upstream's `finally` order.
        defer self._onDidChangeDecorations.endDeferredEmit();
        defer self._eventEmitter.endDeferredEmit(null);
        try self.ensureInitialUndoRedoSnapshot();
        try self._commandManager.pushEOL(eol, group);
    }

    fn _validateEditOperation(self: *TextModel, rawOperation: *IdentifiedSingleEditOperation) ValidAnnotatedEditOperation {
        const validatedRange = self.validateRange(rawOperation.range);

        var opText = if (rawOperation.text) |*text| text.move() else null;
        if (opText) |*text| {
            // Normalize edit when replacement text ends with lone CR and the
            // range ends right before a CRLF in the buffer.
            const endsWithLoneCR = text.items.len > 0 and text.items[text.items.len - 1] == '\r';
            const removeTrailingCR = self.getEOL() == .CRLF and endsWithLoneCR and validatedRange.endColumn == self.getLineMaxColumn(validatedRange.endLineNumber);
            if (removeTrailingCR) {
                text.items = text.items[0 .. text.items.len - 1];
            }
        }

        return ValidAnnotatedEditOperation{
            .identifier = rawOperation.identifier,
            .range = validatedRange,
            .text = opText,
            .forceMoveMarkers = rawOperation.forceMoveMarkers,
            .isAutoWhitespaceEdit = rawOperation.isAutoWhitespaceEdit orelse false,
            ._isTracked = rawOperation._isTracked orelse false,
        };
    }

    fn _validateEditOperations(self: *TextModel, rawOperations: []IdentifiedSingleEditOperation) !ArrayList(ValidAnnotatedEditOperation) {
        const allocator = self.getAllocator();
        var result = try ArrayList(ValidAnnotatedEditOperation).initCapacity(allocator, rawOperations.len);
        for (rawOperations) |*rawOperation| {
            result.appendAssumeCapacity(self._validateEditOperation(rawOperation));
        }
        return result;
    }

    pub fn pushEditOperations(self: *TextModel, beforeCursorState: ?[]Selection, editOperations: []IdentifiedSingleEditOperation, cursorStateComputer: ?CursorStateComputer, group: ?*UndoRedoGroup) !?[]Selection {
        self._onDidChangeDecorations.beginDeferredEmit();
        defer self._onDidChangeDecorations.endDeferredEmit();

        self._eventEmitter.beginDeferredEmit();
        defer self._eventEmitter.endDeferredEmit(null);

        if (editOperations.len == 1 and !(self._options.trimAutoWhitespace and self._trimAutoWhitespaceLines != null)) {
            var single = [_]ValidAnnotatedEditOperation{self._validateEditOperation(&editOperations[0])};
            try self.ensureInitialUndoRedoSnapshot();
            return try self._commandManager.pushEditOperation(beforeCursorState, &single, cursorStateComputer, group);
        }

        var ops = try self._validateEditOperations(editOperations);
        defer ops.deinit(self.getAllocator());
        return try self._pushEditOperations(beforeCursorState, &ops, cursorStateComputer, group);
    }

    fn _pushEditOperations(self: *TextModel, beforeCursorState: ?[]Selection, editOperations: *ArrayList(ValidAnnotatedEditOperation), cursorStateComputer: ?CursorStateComputer, group: ?*UndoRedoGroup) !?[]Selection {
        if (self._options.trimAutoWhitespace and self._trimAutoWhitespaceLines != null) {
            // Go through each saved line number and insert a trim whitespace edit
            // if it is safe to do so (no conflicts with other edits).

            const allocator = self.getAllocator();
            var incomingEdits: ArrayList(struct {
                range: Range,
                text: ?[]const u8,
            }) = .empty;
            defer incomingEdits.deinit(allocator);

            for (editOperations.items) |op| {
                try incomingEdits.append(allocator, .{
                    .range = self.validateRange(op.range),
                    .text = if (op.text) |text| text.items else null,
                });
            }

            // Sometimes, auto-formatters change ranges automatically which can cause undesired auto whitespace trimming near the cursor
            // We'll use the following heuristic: if the edits occur near the cursor, then it's ok to trim auto whitespace
            var editsAreNearCursors = true;
            if (beforeCursorState) |beforeCursorStateItems| {
                for (beforeCursorStateItems) |sel| {
                    var foundEditNearSel = false;
                    for (incomingEdits.items) |edit| {
                        const editRange = edit.range;
                        const selIsAbove = editRange.startLineNumber > sel.endLineNumber;
                        const selIsBelow = sel.startLineNumber > editRange.endLineNumber;
                        if (!selIsAbove and !selIsBelow) {
                            foundEditNearSel = true;
                            break;
                        }
                    }
                    if (!foundEditNearSel) {
                        editsAreNearCursors = false;
                        break;
                    }
                }
            }

            if (editsAreNearCursors) {
                for (self._trimAutoWhitespaceLines.?.items) |trimLineNumber| {
                    const maxLineColumn = self.getLineMaxColumn(trimLineNumber);

                    var allowTrimLine = true;
                    for (incomingEdits.items) |edit| {
                        const editRange = edit.range;
                        const editText = edit.text;

                        if (trimLineNumber < editRange.startLineNumber or trimLineNumber > editRange.endLineNumber) {
                            // `trimLine` is completely outside this edit
                            continue;
                        }

                        // At this point:
                        //   editRange.startLineNumber <= trimLine <= editRange.endLineNumber

                        if (trimLineNumber == editRange.startLineNumber and editRange.startColumn == maxLineColumn and editRange.isEmpty() and editText != null and editText.?.len > 0 and editText.?[0] == '\n') {
                            // This edit inserts a new line (and maybe other text) after `trimLine`
                            continue;
                        }

                        if (trimLineNumber == editRange.startLineNumber and editRange.startColumn == 1 and editRange.isEmpty() and editText != null and editText.?.len > 0 and editText.?[editText.?.len - 1] == '\n') {
                            // This edit inserts a new line (and maybe other text) before `trimLine`
                            continue;
                        }

                        // Looks like we can't trim this line as it would interfere with an incoming edit
                        allowTrimLine = false;
                        break;
                    }

                    if (allowTrimLine) {
                        const trimRange = Range.init(trimLineNumber, 1, trimLineNumber, maxLineColumn);
                        try editOperations.append(allocator, ValidAnnotatedEditOperation.fromRange(trimRange));
                    }
                }
            }

            self._trimAutoWhitespaceLines.?.deinit(self.getAllocator());
            self._trimAutoWhitespaceLines = null;
        }
        try self.ensureInitialUndoRedoSnapshot();
        return try self._commandManager.pushEditOperation(beforeCursorState, editOperations.items, cursorStateComputer, group);
    }

    fn cloneTextForEdit(allocator: Allocator, text: String) !String {
        return try String.dupe(allocator, text.items);
    }

    pub fn _applyUndo(self: *TextModel, changes: ArrayList(TextChange), eol: EOL, resultingAlternativeVersionId: u32, resultingSelection: ?[]Selection) !void {
        var edits: ArrayList(IdentifiedSingleEditOperation) = .empty;
        defer {
            for (edits.items) |*edit| {
                if (edit.text) |*text| text.deinit();
            }
            edits.deinit(self.getAllocator());
        }
        for (changes.items) |*change| {
            const rangeStart = self.getPositionAt(change.newPosition);
            const rangeEnd = self.getPositionAt(change.newEnd());
            try edits.append(self.getAllocator(), .{
                .range = Range.init(rangeStart.lineNumber, rangeStart.column, rangeEnd.lineNumber, rangeEnd.column),
                .text = try cloneTextForEdit(self.getAllocator(), change.oldText),
                .forceMoveMarkers = false,
                .identifier = null,
                .isAutoWhitespaceEdit = null,
                ._isTracked = null,
            });
        }
        try self._applyUndoRedoEdits(edits, eol, true, false, resultingAlternativeVersionId, resultingSelection);
    }

    pub fn _applyRedo(self: *TextModel, changes: ArrayList(TextChange), eol: EOL, resultingAlternativeVersionId: u32, resultingSelection: ?[]Selection) !void {
        var edits: ArrayList(IdentifiedSingleEditOperation) = .empty;
        defer {
            for (edits.items) |*edit| {
                if (edit.text) |*text| text.deinit();
            }
            edits.deinit(self.getAllocator());
        }
        for (changes.items) |*change| {
            const rangeStart = self.getPositionAt(change.oldPosition);
            const rangeEnd = self.getPositionAt(change.oldEnd());
            try edits.append(self.getAllocator(), .{
                .range = Range.init(rangeStart.lineNumber, rangeStart.column, rangeEnd.lineNumber, rangeEnd.column),
                .text = try cloneTextForEdit(self.getAllocator(), change.newText),
                .forceMoveMarkers = false,
                .identifier = null,
                .isAutoWhitespaceEdit = null,
                ._isTracked = null,
            });
        }
        try self._applyUndoRedoEdits(edits, eol, false, true, resultingAlternativeVersionId, resultingSelection);
    }

    fn _applyUndoRedoEdits(self: *TextModel, edits: ArrayList(IdentifiedSingleEditOperation), eol: EOL, isUndoing: bool, isRedoing: bool, resultingAlternativeVersionId: u32, resultingSelection: ?[]Selection) !void {
        self._onDidChangeDecorations.beginDeferredEmit();
        defer self._onDidChangeDecorations.endDeferredEmit();

        self._eventEmitter.beginDeferredEmit();
        defer self._eventEmitter.endDeferredEmit(resultingSelection);

        self._isUndoing = isUndoing;
        defer self._isUndoing = false;

        self._isRedoing = isRedoing;
        defer self._isRedoing = false;

        _ = try self.applyEdits(edits.items, false);
        try self.setEOL(eol);
        self._overwriteAlternativeVersionId(resultingAlternativeVersionId);
    }

    pub fn getAllocator(self: *const TextModel) Allocator {
        return self._buffer.getAllocator();
    }

    fn _emitContentChangedEvent(self: *TextModel, rawChange: ModelRawContentChangedEvent, change: ModelContentChangedEvent) !void {
        var event = InternalModelContentChangeEvent.init(rawChange, change);
        if (self.__isDisposing) {
            // Do not confuse listeners by emitting any event after disposing.
            // The caller transferred ownership of the change payload to us.
            event.deinit(self.getAllocator());
            return;
        }
        self._tokenizationTextModelPart.handleDidChangeContent(change);
        self._bracketPairs.handleDidChangeContent(change);
        self._viewModels.fire(event) catch |err| std.log.err("View model content change failed: {s}", .{@errorName(err)});
        try self._eventEmitter.fire(event);
    }

    fn _createContentChanged2(self: *TextModel, range: Range, rangeOffset: usize, rangeLength: usize, rangeEndPosition: Position, text: String, isUndoing: bool, isRedoing: bool, isFlush: bool, isEolChange: bool) !ModelContentChangedEvent {
        _ = rangeEndPosition;
        var owned_text = text;
        errdefer owned_text.deinit();
        var changes = try std.ArrayList(ModelContentChange).initCapacity(self.getAllocator(), 1);
        changes.appendAssumeCapacity(.{
            .range = range,
            .rangeOffset = rangeOffset,
            .rangeLength = rangeLength,
            .text = owned_text,
        });
        return ModelContentChangedEvent{
            .changes = changes,
            .eol = self._buffer.getEOL(),
            .isEolChange = isEolChange,
            .versionId = self.getVersionId(),
            .isUndoing = isUndoing,
            .isRedoing = isRedoing,
            .isFlush = isFlush,
        };
    }

    pub fn setEOL(self: *TextModel, eol: EOL) !void {
        if (self._buffer.getEOL() == eol) {
            // Nothing to do
            return;
        }

        const oldFullModelRange = self.getFullModelRange();
        const oldModelValueLength = self.getValueLengthInRange(oldFullModelRange, null);
        const endLineNumber = self.getLineCount();
        const endColumn = self.getLineMaxColumn(endLineNumber);

        try self._onBeforeEOLChange();
        try self._buffer.setEOL(eol);
        self._increaseVersionId();
        try self._onAfterEOLChange();

        var rawChanges: std.ArrayList(ModelRawChange) = .empty;
        errdefer rawChanges.deinit(self.getAllocator());
        try rawChanges.append(self.getAllocator(), .{ .eolChanged = ModelRawEOLChanged.init() });

        var eol_value = try self.getValue(null, false);
        errdefer eol_value.deinit();
        try eol_value.ensureOwned(self.getAllocator());
        var contentChanged = try self._createContentChanged2(
            Range.init(1, 1, endLineNumber, endColumn),
            0,
            oldModelValueLength,
            Position.init(endLineNumber, endColumn),
            eol_value.move(),
            false,
            false,
            false,
            true,
        );
        errdefer contentChanged.deinit(self.getAllocator());
        // Ownership transfers to the emitter; it frees the event after the
        // deferred listeners run.
        try self._emitContentChangedEvent(ModelRawContentChangedEvent.init(rawChanges, self._versionId, false, false), contentChanged);
    }

    fn _onBeforeEOLChange(self: *TextModel) !void {
        // Ensure all decorations get their `range` set.
        try self._decorationsTree.ensureAllNodesHaveRanges(self);
    }

    fn _onAfterEOLChange(self: *TextModel) !void {
        // Transform back `range` to offsets
        const versionId = self.getVersionId();
        var allDecorations = try self._decorationsTree.collectNodesPostOrder();
        defer allDecorations.deinit(self.getAllocator());
        for (allDecorations.items) |node| {
            const range = node.range.?; // the range is defined due to `_onBeforeEOLChange`

            // Upstream `delta` is a JS number and may be negative (an edit
            // before the node shifted an ancestor delta left). Keep the
            // arithmetic signed instead of underflowing `usize`.
            const delta: isize = @as(isize, @intCast(node.cachedAbsoluteStart)) - node.start;

            const startOffset = self._buffer.getOffsetAt(range.startLineNumber, range.startColumn);
            const endOffset = self._buffer.getOffsetAt(range.endLineNumber, range.endColumn);

            node.cachedAbsoluteStart = startOffset;
            node.cachedAbsoluteEnd = endOffset;
            node.cachedVersionId = versionId;

            node.start = @as(isize, @intCast(startOffset)) - delta;
            node.end = @as(isize, @intCast(endOffset)) - delta;

            recomputeMaxEnd(node);
        }
    }

    pub fn applyValidatedEdits(self: *TextModel, editOperations: []ValidAnnotatedEditOperation, computeUndoEdits: bool) !?ArrayList(ValidEditOperation) {
        self._onDidChangeDecorations.beginDeferredEmit();
        defer self._onDidChangeDecorations.endDeferredEmit();

        self._eventEmitter.beginDeferredEmit();
        defer self._eventEmitter.endDeferredEmit(null);

        const result = try self._doApplyEdits(editOperations, computeUndoEdits);
        return if (computeUndoEdits) result else null;
    }

    pub fn applyEdits(self: *TextModel, rawOperations: []IdentifiedSingleEditOperation, computeUndoEdits: bool) !?ArrayList(ValidEditOperation) {
        self._onDidChangeDecorations.beginDeferredEmit();
        defer self._onDidChangeDecorations.endDeferredEmit();

        self._eventEmitter.beginDeferredEmit();
        defer self._eventEmitter.endDeferredEmit(null);

        if (rawOperations.len == 1) {
            var single = [_]ValidAnnotatedEditOperation{self._validateEditOperation(&rawOperations[0])};
            const result = try self._doApplyEdits(&single, computeUndoEdits);
            return if (computeUndoEdits) result else null;
        }

        var operations = try self._validateEditOperations(rawOperations);
        defer operations.deinit(self.getAllocator());
        const result = try self._doApplyEdits(operations.items, computeUndoEdits);
        return if (computeUndoEdits) result else null;
    }

    // A listener may edit again before the deferred batch is delivered. A
    // borrowed slice of the piece tree's append buffer could be invalidated.
    fn lineForContentEvent(self: *TextModel, line_number: usize) !String {
        var line = try self.getLineContent(line_number);
        try line.ensureOwned(self.getAllocator());
        return line;
    }

    fn _doApplyEdits(self: *TextModel, rawOperations: []ValidAnnotatedEditOperation, computeUndoEdits: bool) !?ArrayList(ValidEditOperation) {
        const allocator = self.getAllocator();
        const oldLineCount = self._buffer.getLineCount();
        var result = try self._buffer.applyEdits(rawOperations, self._options.trimAutoWhitespace, computeUndoEdits);
        defer result.deinit();

        const newLineCount = self._buffer.getLineCount();

        const contentChanges = result.changes.items;
        if (self._trimAutoWhitespaceLines) |*lines| lines.deinit(allocator);
        self._trimAutoWhitespaceLines = result.trimAutoWhitespaceLineNumbers;
        result.trimAutoWhitespaceLineNumbers = null;

        if (contentChanges.len > 0) {
            // We do a first pass to update decorations
            // because we want to read decorations in the second pass
            // where we will emit content change events
            // and we want to read the final decorations
            for (contentChanges) |change| {
                try self._decorationsTree.acceptReplace(change.modelContentChange.rangeOffset, change.modelContentChange.rangeLength, change.modelContentChange.text.len(), change.forceMoveMarkers);
            }

            self._increaseVersionId();

            const has_content_listeners = self._viewModels.hasListeners() or self._eventEmitter.hasListeners();

            if (!has_content_listeners) {
                for (contentChanges) |_| {
                    self._onDidChangeDecorations.fire();
                }
                if (!self.__isDisposing) {
                    var changes_fallback = StackFallbackAllocator(4 * @sizeOf(ModelContentChange)).init(allocator);
                    var changes = try std.ArrayList(ModelContentChange).initCapacity(changes_fallback.get(), contentChanges.len);
                    defer {
                        for (changes.items) |*change| change.deinit();
                        changes.deinit(changes_fallback.get());
                    }
                    for (contentChanges) |*change| {
                        var copy = change.modelContentChange;
                        copy.text = change.modelContentChange.text.move();
                        changes.appendAssumeCapacity(copy);
                    }
                    const changedEvent = ModelContentChangedEvent{
                        .changes = changes,
                        .eol = self._buffer.getEOL(),
                        .isEolChange = false,
                        .versionId = self.getVersionId(),
                        .isUndoing = self._isUndoing,
                        .isRedoing = self._isRedoing,
                        .isFlush = false,
                    };
                    self._tokenizationTextModelPart.handleDidChangeContent(changedEvent);
                    self._bracketPairs.handleDidChangeContent(changedEvent);
                }
            } else {
                var rawContentChanges: std.ArrayList(ModelRawChange) = .empty;
                errdefer {
                    for (rawContentChanges.items) |*change| change.deinit();
                    rawContentChanges.deinit(allocator);
                }

                const has_injected_decorations = self._decorationsTree._injectedTextDecorationsTree.root != @import("intervalTree.zig").SENTINEL;
                var lineCount = oldLineCount;
                for (contentChanges) |change| {
                    const res = countEOL(change.modelContentChange.text.items);
                    const eolCount = res.eolCount;
                    self._onDidChangeDecorations.fire();

                    const startLineNumber = change.modelContentChange.range.startLineNumber;
                    const endLineNumber = change.modelContentChange.range.endLineNumber;

                    const deletingLinesCnt: usize = endLineNumber - startLineNumber;
                    const insertingLinesCnt = eolCount;
                    const editingLinesCnt: usize = @min(deletingLinesCnt, insertingLinesCnt);

                    lineCount = lineCount - deletingLinesCnt + insertingLinesCnt;
                    // Edits run bottom to top. The lines below this edit's start
                    // have their final count, even if earlier edits shift them.
                    const linesBelowStart = lineCount - startLineNumber;
                    const currentEditStartLineNumber = newLineCount - linesBelowStart;
                    const firstEditLineNumber: usize = currentEditStartLineNumber;
                    const lastInsertedLineNumber: usize = currentEditStartLineNumber + insertingLinesCnt;
                    const line_count_now = self.getLineCount();
                    const first_valid_line = @max(@as(usize, 1), @min(firstEditLineNumber, line_count_now));
                    const last_valid_line = @max(@as(usize, 1), @min(lastInsertedLineNumber, line_count_now));

                    var injectedTextInEditedRange: ArrayList(LineInjectedText) = .empty;
                    defer injectedTextInEditedRange.deinit(allocator);
                    if (has_injected_decorations) {
                        var decorationsWithInjectedTextInEditedRange = try self._decorationsTree.getInjectedTextInInterval(self, self.getOffsetAt(Position.init(first_valid_line, 1)), self.getOffsetAt(Position.init(last_valid_line, self.getLineMaxColumn(last_valid_line))), 0);
                        defer decorationsWithInjectedTextInEditedRange.deinit(self.getAllocator());
                        if (decorationsWithInjectedTextInEditedRange.items.len > 0) {
                            injectedTextInEditedRange = try LineInjectedText.fromDecorations(allocator, decorationsWithInjectedTextInEditedRange.items);
                        }
                    }

                    {
                        var injectedTextInEditedRangeQueue = ArrayQueue(LineInjectedText).init(injectedTextInEditedRange.items);

                        var j: usize = editingLinesCnt;
                        while (j >= 0) {
                            const editLineNumber = startLineNumber + j;
                            const currentEditLineNumber = currentEditStartLineNumber + j;

                            const copied_injected: ?[]const LineInjectedText = if (injectedTextInEditedRange.items.len > 0) blk: {
                                _ = injectedTextInEditedRangeQueue.takeFromEndWhile(usize, currentEditLineNumber, struct {
                                    fn predicate(ctx: usize, r: LineInjectedText) bool {
                                        return r.lineNumber > ctx;
                                    }
                                }.predicate);
                                const decorationsInCurrentLine = injectedTextInEditedRangeQueue.takeFromEndWhile(usize, currentEditLineNumber, struct {
                                    fn predicate(ctx: usize, r: LineInjectedText) bool {
                                        return r.lineNumber == ctx;
                                    }
                                }.predicate);
                                break :blk if (decorationsInCurrentLine) |slice| try LineInjectedText.cloneForEvent(allocator, slice) else null;
                            } else null;
                            errdefer if (copied_injected) |slice| LineInjectedText.freeEventCopy(allocator, slice);
                            var line_changed = ModelRawLineChanged.init(
                                editLineNumber,
                                currentEditLineNumber,
                                try self.lineForContentEvent(currentEditLineNumber),
                                copied_injected,
                            );
                            line_changed.injected_text_allocator = if (copied_injected != null) allocator else null;
                            errdefer line_changed.detail.deinit();
                            try rawContentChanges.append(allocator, .{ .lineChanged = line_changed });

                            if (j == 0) break;
                            j -= 1;
                        }
                    }

                    if (editingLinesCnt < deletingLinesCnt) {
                        // Must delete some lines
                        const spliceStartLineNumber = startLineNumber + editingLinesCnt;
                        try rawContentChanges.append(allocator, .{ .linesDeleted = ModelRawLinesDeleted.init(spliceStartLineNumber + 1, endLineNumber, currentEditStartLineNumber + editingLinesCnt) });
                    }

                    if (editingLinesCnt < insertingLinesCnt) {
                        var injectedTextInEditedRangeQueue = ArrayQueue(LineInjectedText).init(injectedTextInEditedRange.items);
                        // Must insert some lines
                        const spliceLineNumber = startLineNumber + editingLinesCnt;
                        const cnt = insertingLinesCnt - editingLinesCnt;
                        const fromLineNumber = currentEditStartLineNumber + editingLinesCnt + 1;
                        var injectedTexts = try ArrayList(?[]const LineInjectedText).initCapacity(allocator, cnt);
                        errdefer {
                            for (injectedTexts.items) |maybe_slice| if (maybe_slice) |slice| LineInjectedText.freeEventCopy(allocator, slice);
                            injectedTexts.deinit(allocator);
                        }
                        var newLines = try ArrayList(String).initCapacity(allocator, cnt);
                        errdefer {
                            for (newLines.items) |line| line.deinit();
                            newLines.deinit(allocator);
                        }
                        var i: usize = 0;
                        while (i < cnt) : (i += 1) {
                            const lineNumber = fromLineNumber + i;
                            newLines.appendAssumeCapacity(try self.lineForContentEvent(lineNumber));

                            const copied_injected: ?[]const LineInjectedText = if (injectedTextInEditedRange.items.len > 0) blk: {
                                _ = injectedTextInEditedRangeQueue.takeWhile(usize, lineNumber, struct {
                                    fn predicate(ctx: usize, r: LineInjectedText) bool {
                                        return r.lineNumber < ctx;
                                    }
                                }.predicate);
                                const line_injected = injectedTextInEditedRangeQueue.takeWhile(usize, lineNumber, struct {
                                    fn predicate(ctx: usize, r: LineInjectedText) bool {
                                        return r.lineNumber == ctx;
                                    }
                                }.predicate);
                                break :blk if (line_injected) |slice| try LineInjectedText.cloneForEvent(allocator, slice) else null;
                            } else null;
                            injectedTexts.appendAssumeCapacity(copied_injected);
                        }

                        const inserted_event = ModelRawLinesInserted.init(allocator, spliceLineNumber + 1, fromLineNumber, cnt, newLines, injectedTexts);
                        try rawContentChanges.append(allocator, .{ .linesInserted = inserted_event });
                    }
                }

                var changes = try std.ArrayList(ModelContentChange).initCapacity(allocator, contentChanges.len);
                errdefer {
                    for (changes.items) |*change| change.deinit();
                    changes.deinit(allocator);
                }
                for (contentChanges) |*change| {
                    var copy = change.modelContentChange;
                    // The deferred emitter owns the change list until it dispatches
                    // the event, so the text must not stay borrowed from the
                    // `ApplyEditsResult` that lives only for this call.
                    copy.text = change.modelContentChange.text.move();
                    try copy.text.ensureOwned(allocator);
                    changes.appendAssumeCapacity(copy);
                }

                const changedEvent = ModelContentChangedEvent{
                    .changes = changes,
                    .eol = self._buffer.getEOL(),
                    .isEolChange = false,
                    .versionId = self.getVersionId(),
                    .isUndoing = self._isUndoing,
                    .isRedoing = self._isRedoing,
                    .isFlush = false,
                };
                // Ownership of `changedEvent` transfers to the emitter, which
                // releases it after the (possibly deferred) listeners run.
                try self._emitContentChangedEvent(
                    ModelRawContentChangedEvent.init(rawContentChanges, self.getVersionId(), self._isUndoing, self._isRedoing),
                    changedEvent,
                );
            }
        }

        const reverseEdits = result.reverseEdits;
        result.reverseEdits = null;
        return reverseEdits;
    }

    /// Helix `goto_last_modification`: end of the last change in the current
    /// undo-stack revision, including after undo (the closest past element is
    /// used instead of requiring a clean redo branch).
    pub fn getLastEditPosition(self: *TextModel) ?Position {
        const element = (self._undoRedoService.getLastPastElement(self.uri()) catch return null) orelse return null;
        const edit = EditStackElement.fromPlatform(element) orelse return null;
        const offset = switch (edit) {
            .single_model => |single| single.lastEditPosition(self, self.getAllocator()),
            .multi_model => null,
        } orelse return null;
        const length = self.getValueLength(null, false);
        return self.getPositionAt(@min(offset, length));
    }

    pub fn undo(self: *TextModel) !void {
        try self._undoRedoService.undo(.{ .uri = self.uri() });
    }

    pub fn canUndo(self: *TextModel) !bool {
        return try self._undoRedoService.canUndo(.{ .uri = self.uri() });
    }

    pub fn redo(self: *TextModel) !void {
        try self._undoRedoService.redo(.{ .uri = self.uri() });
    }

    pub fn canRedo(self: *TextModel) !bool {
        return try self._undoRedoService.canRedo(.{ .uri = self.uri() });
    }

    //#region Decorations

    fn handleBeforeFireDecorationsChangedEvent(self: *TextModel, affectedInjectedTextLines: ?Set(usize), affectedLineHeights: ?SetWithKey(LineHeightChangingDecoration)) !void {
        // This is called before the decoration changed event is fired.

        if (affectedInjectedTextLines) |lines| {
            if (lines.count() > 0) {
                const affectedLines = lines.list;

                var lineChangeEvents: ArrayList(ModelRawLineChanged) = .empty;
                defer {
                    for (lineChangeEvents.items) |*event| event.deinit();
                    lineChangeEvents.deinit(self.getAllocator());
                }

                try lineChangeEvents.ensureTotalCapacity(self.getAllocator(), affectedLines.items.len);
                for (affectedLines.items) |lineNumber| {
                    const allocator = self.getAllocator();
                    const injected = try self.getInjectedTextInLine(lineNumber);
                    defer allocator.free(injected);
                    const detail = try self.lineForContentEvent(lineNumber);
                    errdefer detail.deinit();
                    var event = ModelRawLineChanged.init(lineNumber, lineNumber, detail, try LineInjectedText.cloneForEvent(allocator, injected));
                    event.injected_text_allocator = allocator;
                    lineChangeEvents.appendAssumeCapacity(event);
                }
                try self._onDidChangeInjectedText.fire(ModelInjectedTextChangedEvent.init(lineChangeEvents.items));
            }
        }
        if (affectedLineHeights) |items| {
            var heights = items;
            if (heights.count() > 0) {
                var affectedLines = heights.map.valueIterator();
                var lineHeightChangeEvent: ArrayList(ModelLineHeightChanged) = .empty;
                defer lineHeightChangeEvent.deinit(self.getAllocator());

                while (affectedLines.next()) |specialLineHeightChange| {
                    try lineHeightChangeEvent.append(self.getAllocator(), ModelLineHeightChanged.init(@intCast(specialLineHeightChange.ownerId), specialLineHeightChange.decorationId, specialLineHeightChange.lineNumber, specialLineHeightChange.lineHeight));
                }
                try self._onDidChangeLineHeight.fire(ModelLineHeightChangedEvent.init(lineHeightChangeEvent.items));
            }
        }
    }

    pub fn changeDecorations(
        self: *TextModel,
        comptime T: type,
        context: anytype,
        comptime callback: fn (*ModelDecorationsChangeAccessor, @TypeOf(context)) anyerror!T,
        ownerId: usize,
    ) !T {
        self._onDidChangeDecorations.beginDeferredEmit();
        defer self._onDidChangeDecorations.endDeferredEmit();
        var accessor = ModelDecorationsChangeAccessor.init(self, ownerId);
        return callback(&accessor, context);
    }

    pub fn deltaDecorations(self: *TextModel, oldDecorations: []const u64, newDecorations: []const ModelDeltaDecoration, ownerId: usize) ![]u64 {
        if (oldDecorations.len == 0 and newDecorations.len == 0) {
            // nothing to do
            return self.getAllocator().alloc(u64, 0);
        }

        self._deltaDecorationCallCnt += 1;
        defer self._deltaDecorationCallCnt -= 1;
        if (self._deltaDecorationCallCnt > 1) {
            std.debug.print("Invoking deltaDecorations recursively could lead to leaking decorations.\n", .{});
            // onUnexpectedError(new Error(`Invoking deltaDecorations recursively could lead to leaking decorations.`));
        }
        self._onDidChangeDecorations.beginDeferredEmit();
        defer self._onDidChangeDecorations.endDeferredEmit();
        return try self._deltaDecorationsImpl(ownerId, oldDecorations, newDecorations, false);
    }

    fn _getTrackedRange(self: *TextModel, id: []const u8) ?Range {
        return self.getDecorationRange(id);
    }

    fn _setTrackedRange(self: *TextModel, id: ?u64, newRange: ?Range, newStickiness: TrackedRangeStickiness) !?u64 {
        const node = (if (id) |id_| self._decorations.get(id_) else null);

        if (node == null) {
            if (newRange == null) {
                // node doesn't exist, the request is to delete => nothing to do
                return null;
            }
            // node doesn't exist, the request is to set => add the tracked range
            const ids = try self._deltaDecorationsImpl(0, &[_]u64{}, &[_]ModelDeltaDecoration{.{ .range = newRange.?, .options = @constCast(TRACKED_RANGE_OPTIONS[@backingInt(newStickiness)]) }}, true);
            defer self.getAllocator().free(ids);
            return if (ids.len > 0) ids[0] else null;
        }

        const existing = node.?;
        if (newRange == null) {
            // node exists, the request is to delete => delete node
            self._decorationsTree.delete(existing);
            _ = self._decorations.remove(existing.id);
            self._decorationsTree.destroyNode(existing);
            return null;
        }

        var node_ = existing;
        const newRange_ = newRange.?;

        // node exists, the request is to set => change the tracked range and its options
        const range = self._validateRangeRelaxedNoAllocations(newRange_);
        const startOffset = self._buffer.getOffsetAt(range.startLineNumber, range.startColumn);
        const endOffset = self._buffer.getOffsetAt(range.endLineNumber, range.endColumn);

        self._decorationsTree.delete(node_);
        node_.reset(self.getVersionId(), startOffset, endOffset, range);
        node_.setOptions(@constCast(TRACKED_RANGE_OPTIONS[@backingInt(newStickiness)]));
        self._decorationsTree.insert(node_);
        return node_.id;
    }

    pub fn removeAllDecorationsWithOwnerId(self: *TextModel, ownerId: usize) !void {
        var nodes = try self._decorationsTree.collectNodesFromOwner(ownerId);
        defer nodes.deinit(self.getAllocator());
        if (nodes.items.len == 0) return;
        self._onDidChangeDecorations.beginDeferredEmit();
        self._onDidChangeDecorations._shouldFireDeferred = true;
        defer self._onDidChangeDecorations.endDeferredEmit();
        for (nodes.items) |node| {
            self._decorationsTree.delete(node);
            _ = self._decorations.remove(node.id);
            self._decorationsTree.destroyNode(node);
        }
    }

    pub fn createTrackedRange(self: *TextModel, range: Range, stickiness: TrackedRangeStickiness) !u64 {
        return (try self._setTrackedRange(null, range, stickiness)) orelse error.TrackedRangeFailed;
    }

    /// Port of `_setTrackedRange`: updates an existing tracked range in place
    /// or creates one. Used by cursor selection markers.
    pub fn setTrackedRange(self: *TextModel, id: ?u64, range: ?Range, stickiness: TrackedRangeStickiness) !?u64 {
        return self._setTrackedRange(id, range, stickiness);
    }

    pub fn getTrackedRange(self: *TextModel, id: u64) ?Range {
        return self.getDecorationRange(id);
    }

    pub fn removeTrackedRange(self: *TextModel, id: u64) void {
        _ = self._setTrackedRange(id, null, .NeverGrowsWhenTypingAtEdges) catch {};
    }

    /// Public single-decoration option update used by contributions that keep
    /// their own decoration handles (the snippet session placeholder groups and
    /// `FindDecorations`).
    pub fn changeDecorationOptionsById(self: *TextModel, decorationId: u64, options: *ModelDecorationOptions) void {
        self._onDidChangeDecorations.beginDeferredEmit();
        defer self._onDidChangeDecorations.endDeferredEmit();
        self._changeDecorationOptionsImpl(0, decorationId, options);
    }

    /// Batches multiple `deltaDecorations` / `changeDecorationOptionsById` calls
    /// into one decoration-change notification, matching upstream
    /// `changeDecorations`.
    pub fn beginDeferredDecorationsEmit(self: *TextModel) void {
        self._onDidChangeDecorations.beginDeferredEmit();
    }

    pub fn endDeferredDecorationsEmit(self: *TextModel) void {
        self._onDidChangeDecorations.endDeferredEmit();
    }

    pub fn getDecorationOptions(self: *TextModel, decorationId: u64) ?ModelDecorationOptions {
        const node = self._decorations.get(decorationId);
        if (node == null) {
            return null;
        }
        return node.?.options.*;
    }

    pub fn getDecorationRange(self: *TextModel, decorationId: u64) ?Range {
        const node = self._decorations.get(decorationId);
        if (node == null) {
            return null;
        }
        return self._decorationsTree.getNodeRange(self, node.?);
    }

    pub fn getLineDecorations(self: *TextModel, lineNumber: usize, ownerId: usize, filterOutValidation: bool) ![]ModelDecoration {
        if (lineNumber < 1 or lineNumber > self.getLineCount()) {
            return &[_]ModelDecoration{};
        }
        return try self.getLinesDecorations(lineNumber, lineNumber, ownerId, filterOutValidation, false);
    }

    pub fn getLinesDecorations(self: *TextModel, startLineNumber: usize, endLineNumber: usize, ownerId: usize, filterOutValidation: bool, onlyMarginDecorations: bool) ![]ModelDecoration {
        const lineCount = self.getLineCount();
        const startLineNumber_ = @min(lineCount, @max(1, startLineNumber));
        const endLineNumber_ = @min(lineCount, @max(1, endLineNumber));
        const endColumn = self.getLineMaxColumn(endLineNumber_);
        const range = Range.init(startLineNumber_, 1, endLineNumber_, endColumn);

        var decorations = try self._getDecorationsInRange(range, ownerId, filterOutValidation, onlyMarginDecorations);
        errdefer decorations.deinit(self.getAllocator());
        if (self._options.bracketPairColorizationOptions.enabled) {
            try self._decorationProvider.appendDecorationsInRange(range, ownerId, filterOutValidation, false, &decorations);
        }
        return decorations.toOwnedSlice(self.getAllocator());
    }

    pub fn getDecorationsInRange(self: *TextModel, range: Range, ownerId: usize, filterOutValidation: bool, onlyMinimapDecorations: bool, onlyMarginDecorations: bool) ![]ModelDecoration {
        const validatedRange = self.validateRange(range);

        var decorations = try self._getDecorationsInRange(validatedRange, ownerId, filterOutValidation, onlyMarginDecorations);
        errdefer decorations.deinit(self.getAllocator());
        if (self._options.bracketPairColorizationOptions.enabled and !onlyMinimapDecorations) {
            try self._decorationProvider.appendDecorationsInRange(validatedRange, ownerId, filterOutValidation, onlyMinimapDecorations, &decorations);
        }
        return decorations.toOwnedSlice(self.getAllocator());
    }

    pub fn getOverviewRulerDecorations(self: *TextModel, ownerId: usize, filterOutValidation: bool) ![]ModelDecoration {
        var decorations = try self._decorationsTree.getAll(self, ownerId, filterOutValidation, true, false);
        return decorations.toOwnedSlice(self.getAllocator());
    }

    /// Upstream `getFontDecorationsInRange`: only decorations that opt into
    /// font overriding, from the model tree (token font decorations have no
    /// provider in this port).
    pub fn getFontDecorationsInRange(self: *TextModel, range: Range, ownerId: usize) ![]ModelDecoration {
        const validated = self.validateRange(range);
        var decorations = try self._decorationsTree.getAllInInterval(
            self,
            self.getOffsetAt(validated.getStartPosition()),
            self.getOffsetAt(validated.getEndPosition()),
            ownerId,
            false,
            false,
        );
        defer decorations.deinit(self.getAllocator());

        var result: std.ArrayList(ModelDecoration) = .empty;
        errdefer result.deinit(self.getAllocator());
        for (decorations.items) |decoration| {
            if (decoration.options.affectsFont orelse false) try result.append(self.getAllocator(), decoration);
        }
        return result.toOwnedSlice(self.getAllocator());
    }

    pub fn getInjectedTextDecorations(self: *TextModel, ownerId: usize) ![]ModelDecoration {
        var decorations = try self._decorationsTree.getAllInjectedText(self, ownerId);
        return decorations.toOwnedSlice(self.getAllocator());
    }

    pub fn getCustomLineHeightsDecorations(self: *TextModel, ownerId: usize) ![]ModelDecoration {
        var decorations = try self._decorationsTree.getAllCustomLineHeights(self, ownerId);
        return decorations.toOwnedSlice(self.getAllocator());
    }

    pub fn getInjectedTextInLine(self: *TextModel, lineNumber: usize) ![]LineInjectedText {
        return self.getLineInjectedText(lineNumber, 0);
    }

    pub fn getLineInjectedText(self: *TextModel, lineNumber: usize, editor_id: usize) ![]LineInjectedText {
        if (self._decorationsTree._injectedTextDecorationsTree.root == @import("intervalTree.zig").SENTINEL) {
            return &[_]LineInjectedText{};
        }
        const startOffset = self._buffer.getOffsetAt(lineNumber, 1);
        const endOffset = startOffset + self._buffer.getLineLength(lineNumber);

        const versionId = self.getVersionId();
        var fallback = StackFallbackAllocator(32 * @sizeOf(*IntervalNode)).init(self.getAllocator());
        const scratch = fallback.get();
        var nodes: ArrayList(*IntervalNode) = .empty;
        defer nodes.deinit(scratch);
        try self._decorationsTree._injectedTextDecorationsTree.intervalSearchInto(scratch, startOffset, endOffset, 0, false, versionId, false, &nodes);
        if (nodes.items.len == 0) {
            return &[_]LineInjectedText{};
        }

        var count: usize = 0;
        var visible: usize = 0;
        for (nodes.items) |node| {
            if (node.range == null) {
                node.range = self.getRangeAt(node.cachedAbsoluteStart, node.cachedAbsoluteEnd);
            }
            const range = node.range.?;
            if (!((node.options.showIfCollapsed orelse false) or !range.isEmpty())) continue;
            if (!node.toModelDecoration().visibleTo(editor_id)) continue;
            nodes.items[visible] = node;
            visible += 1;
            if (node.options.before) |before| {
                if (before.content.len > 0 and range.startLineNumber == lineNumber) count += 1;
            }
            if (node.options.after) |after| {
                if (after.content.len > 0 and range.endLineNumber == lineNumber) count += 1;
            }
        }
        if (count == 0) {
            return &[_]LineInjectedText{};
        }

        const out = try self.getAllocator().alloc(LineInjectedText, count);
        var idx: usize = 0;
        for (nodes.items[0..visible]) |node| {
            const range = node.range.?;
            if (node.options.before) |before| {
                if (before.content.len > 0 and range.startLineNumber == lineNumber) {
                    out[idx] = LineInjectedText.init(node.ownerId, range.startLineNumber, range.startColumn, before, 0);
                    idx += 1;
                }
            }
            if (node.options.after) |after| {
                if (after.content.len > 0 and range.endLineNumber == lineNumber) {
                    out[idx] = LineInjectedText.init(node.ownerId, range.endLineNumber, range.endColumn, after, 1);
                    idx += 1;
                }
            }
        }
        if (out.len > 1) {
            std.sort.heap(LineInjectedText, out, {}, struct {
                fn lessThan(_: void, a: LineInjectedText, b: LineInjectedText) bool {
                    if (a.lineNumber == b.lineNumber) {
                        if (a.column == b.column) return a.order < b.order;
                        return a.column < b.column;
                    }
                    return a.lineNumber < b.lineNumber;
                }
            }.lessThan);
        }
        return out;
    }

    pub fn getAllDecorations(self: *TextModel, ownerId: usize, filterOutValidation: bool) ![]ModelDecoration {
        var result = try self._decorationsTree.getAll(self, ownerId, filterOutValidation, false, false);
        errdefer result.deinit(self.getAllocator());
        if (self._options.bracketPairColorizationOptions.enabled) {
            const line_count = self.getLineCount();
            const full_range = Range.init(1, 1, line_count, self.getLineMaxColumn(line_count));
            try self._decorationProvider.appendDecorationsInRange(full_range, ownerId, filterOutValidation, false, &result);
        }
        return result.toOwnedSlice(self.getAllocator());
    }

    pub fn getAllMarginDecorations(self: *TextModel, ownerId: usize) ![]ModelDecoration {
        var result = try self._decorationsTree.getAll(self, ownerId, false, false, true);
        return result.toOwnedSlice(self.getAllocator());
    }

    /// Authored line-margin decorations used by the terminal's automatic
    /// line-decoration cell reservation. Dynamic bracket/font providers only
    /// supply inline classes and must not be materialized for gutter geometry.
    pub fn getAllLineDecorations(self: *TextModel, ownerId: usize) ![]ModelDecoration {
        var result = try self._decorationsTree.getAll(self, ownerId, false, false, false);
        var count: usize = 0;
        for (result.items) |decoration| {
            if (decoration.options.linesDecorationsClassName == null) continue;
            result.items[count] = decoration;
            count += 1;
        }
        result.shrinkRetainingCapacity(count);
        return result.toOwnedSlice(self.getAllocator());
    }

    fn _getDecorationsInRange(self: *TextModel, filterRange: Range, filterOwnerId: usize, filterOutValidation: bool, onlyMarginDecorations: bool) !std.ArrayList(ModelDecoration) {
        const startOffset = self._buffer.getOffsetAt(filterRange.startLineNumber, filterRange.startColumn);
        const endOffset = self._buffer.getOffsetAt(filterRange.endLineNumber, filterRange.endColumn);
        return try self._decorationsTree.getAllInInterval(self, startOffset, endOffset, filterOwnerId, filterOutValidation, onlyMarginDecorations);
    }

    pub fn getRangeAt(self: *TextModel, start: usize, end: usize) Range {
        return self._buffer.getRangeAt(start, end - start);
    }

    fn _changeDecorationImpl(self: *TextModel, ownerId: usize, decorationId: u64, _range: Range) void {
        if (self._decorations.get(decorationId)) |node| {
            if (node.options.after != null) {
                const oldRange = self.getDecorationRange(decorationId);
                self._onDidChangeDecorations.recordLineAffectedByInjectedText(oldRange.?.endLineNumber);
            }

            if (node.options.before != null) {
                const oldRange = self.getDecorationRange(decorationId);
                self._onDidChangeDecorations.recordLineAffectedByInjectedText(oldRange.?.startLineNumber);
            }
            if (node.options.lineHeight != null) {
                const oldRange = self.getDecorationRange(decorationId);
                self._onDidChangeDecorations.recordLineAffectedByLineHeightChange(@intCast(ownerId), decorationId, oldRange.?.startLineNumber, null);
            }

            const range = self._validateRangeRelaxedNoAllocations(_range);
            const startOffset = self._buffer.getOffsetAt(range.startLineNumber, range.startColumn);
            const endOffset = self._buffer.getOffsetAt(range.endLineNumber, range.endColumn);

            self._decorationsTree.delete(node);
            node.reset(self.getVersionId(), startOffset, endOffset, range);
            self._decorationsTree.insert(node);
            self._onDidChangeDecorations.checkAffectedAndFire(node.options);

            if (node.options.after != null) {
                self._onDidChangeDecorations.recordLineAffectedByInjectedText(range.endLineNumber);
            }
            if (node.options.before != null) {
                self._onDidChangeDecorations.recordLineAffectedByInjectedText(range.startLineNumber);
            }
            if (node.options.lineHeight != null) {
                self._onDidChangeDecorations.recordLineAffectedByLineHeightChange(@intCast(ownerId), decorationId, range.startLineNumber, node.options.lineHeight);
            }
        }
    }

    fn _changeDecorationOptionsImpl(self: *TextModel, ownerId: usize, decorationId: u64, options: *ModelDecorationOptions) void {
        self._normalizeDecorationOptions(options);
        if (self._decorations.get(decorationId)) |node| {
            const nodeWasInOverviewRuler = (node.options.overviewRuler != null and node.options.overviewRuler.?.color != null);
            const nodeIsInOverviewRuler = (options.overviewRuler != null and options.overviewRuler.?.color != null);

            self._onDidChangeDecorations.checkAffectedAndFire(node.options);
            self._onDidChangeDecorations.checkAffectedAndFire(options);

            if (node.options.after != null or options.after != null) {
                const nodeRange = self._decorationsTree.getNodeRange(self, node);
                self._onDidChangeDecorations.recordLineAffectedByInjectedText(nodeRange.endLineNumber);
            }
            if (node.options.before != null or options.before != null) {
                const nodeRange = self._decorationsTree.getNodeRange(self, node);
                self._onDidChangeDecorations.recordLineAffectedByInjectedText(nodeRange.startLineNumber);
            }
            if (node.options.lineHeight != null or options.lineHeight != null) {
                const nodeRange = self._decorationsTree.getNodeRange(self, node);
                self._onDidChangeDecorations.recordLineAffectedByLineHeightChange(@intCast(ownerId), decorationId, nodeRange.startLineNumber, options.lineHeight);
            }

            const movedInOverviewRuler = nodeWasInOverviewRuler != nodeIsInOverviewRuler;
            const changedWhetherInjectedText = isOptionsInjectedText(options) != isNodeInjectedText(node);
            if (movedInOverviewRuler or changedWhetherInjectedText) {
                self._decorationsTree.delete(node);
                node.setOptions(options);
                self._decorationsTree.insert(node);
            } else {
                node.setOptions(options);
            }
        }
    }

    /// Upstream normalizes options into a fresh `ModelDecorationOptions`
    /// instance. The port normalizes the caller's object in place (idempotent);
    /// class-name cleaning and tooltip HTML encoding remain unported.
    fn _normalizeDecorationOptions(_: *TextModel, options: *ModelDecorationOptions) void {
        if (options.stickiness == null) {
            options.stickiness = .AlwaysGrowsWhenTypingAtEdges;
        }
        if (options.zIndex == null) options.zIndex = 0;
        if (options.lineHeight) |height| {
            if (height > LINE_HEIGHT_CEILING) options.lineHeight = LINE_HEIGHT_CEILING;
        }
    }

    fn _deltaDecorationsImpl(self: *TextModel, ownerId: usize, oldDecorationsIds: []const u64, newDecorations: []const ModelDeltaDecoration, suppressEvents: bool) ![]u64 {
        const versionId = self.getVersionId();

        const oldDecorationsLen = oldDecorationsIds.len;
        var oldDecorationIndex: usize = 0;

        const newDecorationsLen = newDecorations.len;
        var newDecorationIndex: usize = 0;

        self._onDidChangeDecorations.beginDeferredEmit();
        defer self._onDidChangeDecorations.endDeferredEmit();

        var result = try std.ArrayList(u64).initCapacity(self.getAllocator(), newDecorationsLen);
        while (oldDecorationIndex < oldDecorationsLen or newDecorationIndex < newDecorationsLen) {
            var node: ?*IntervalNode = null;

            if (oldDecorationIndex < oldDecorationsLen) {
                // (1) get ourselves an old node
                var decorationId: u64 = undefined;
                // Upstream skips ids that no longer resolve (a node may have
                // been removed through another accessor) but stops at the
                // first id that does resolve, so the node can be reused for
                // the paired new decoration.
                while (true) {
                    decorationId = oldDecorationsIds[oldDecorationIndex];
                    oldDecorationIndex += 1;
                    node = self._decorations.get(decorationId);

                    if (node == null and oldDecorationIndex < oldDecorationsLen) {
                        continue;
                    } else {
                        break;
                    }
                }

                // (2) remove the node from the tree (if it exists)
                if (node) |node_| {
                    if (node_.options.after != null) {
                        const nodeRange = self._decorationsTree.getNodeRange(self, node_);
                        self._onDidChangeDecorations.recordLineAffectedByInjectedText(nodeRange.endLineNumber);
                    }
                    if (node_.options.before != null) {
                        const nodeRange = self._decorationsTree.getNodeRange(self, node_);
                        self._onDidChangeDecorations.recordLineAffectedByInjectedText(nodeRange.startLineNumber);
                    }
                    if (node_.options.lineHeight != null) {
                        const nodeRange = self._decorationsTree.getNodeRange(self, node_);
                        self._onDidChangeDecorations.recordLineAffectedByLineHeightChange(@intCast(ownerId), decorationId, nodeRange.startLineNumber, null);
                    }
                    self._decorationsTree.delete(node_);

                    if (!suppressEvents) {
                        self._onDidChangeDecorations.checkAffectedAndFire(node_.options);
                    }
                }
            }

            if (newDecorationIndex < newDecorationsLen) {
                // (3) create a new node if necessary
                if (node == null) {
                    self._lastDecorationId += 1;
                    const internalDecorationId = self._lastDecorationId;
                    const decorationId: u64 = @as(u64, @intCast(self._instanceId)) << 32 | @as(u64, @intCast(internalDecorationId));
                    const new_node = try self._decorationsTree.createNode(decorationId, 0, 0);
                    errdefer self._decorationsTree.destroyNode(new_node);
                    node = new_node;
                    try self._decorations.put(decorationId, new_node);
                }

                // (4) initialize node
                var node_ = node.?;
                const newDecoration = newDecorations[newDecorationIndex];
                const range = self._validateRangeRelaxedNoAllocations(newDecoration.range);
                const options = newDecoration.options;
                self._normalizeDecorationOptions(options);
                const startOffset = self._buffer.getOffsetAt(range.startLineNumber, range.startColumn);
                const endOffset = self._buffer.getOffsetAt(range.endLineNumber, range.endColumn);

                node_.ownerId = ownerId;
                node_.reset(versionId, startOffset, endOffset, range);
                node_.setOptions(options);

                if (node_.options.after != null) {
                    self._onDidChangeDecorations.recordLineAffectedByInjectedText(range.endLineNumber);
                }
                if (node_.options.before != null) {
                    self._onDidChangeDecorations.recordLineAffectedByInjectedText(range.startLineNumber);
                }
                if (node_.options.lineHeight != null) {
                    self._onDidChangeDecorations.recordLineAffectedByLineHeightChange(@intCast(ownerId), node_.id, range.startLineNumber, node_.options.lineHeight);
                }
                if (!suppressEvents) {
                    self._onDidChangeDecorations.checkAffectedAndFire(options);
                }

                self._decorationsTree.insert(node_);

                result.appendAssumeCapacity(node_.id);

                newDecorationIndex += 1;
            } else {
                if (node) |node_| {
                    _ = self._decorations.remove(node_.id);
                    self._decorationsTree.destroyNode(node_);
                }
            }
        }

        return result.toOwnedSlice(self.getAllocator());
    }

    //#endregion

    //#region Tokenization
    pub fn getLanguageId(self: *TextModel) []const u8 {
        return self._tokenizationTextModelPart.getLanguageId();
    }

    pub fn setLanguage(self: *TextModel, languageId: []const u8) void {
        self._setLanguage(languageId);
    }

    fn _setLanguage(self: *TextModel, languageId: []const u8) void {
        self._tokenizationTextModelPart.setLanguageId(languageId, "TextModel.setLanguage");
        self._bracketPairs.handleDidChangeLanguage();
        self._languageService.requestRichLanguageFeatures(languageId);
    }

    pub fn bracketPairs(self: *TextModel) *BracketPairsTextModelPart {
        return &self._bracketPairs;
    }

    /// Upstream `TextModel.guides`: bracket-pair and indentation guide queries.
    pub fn guides(self: *TextModel) *GuidesTextModelPart {
        return &self._guides;
    }

    pub fn getBracketPairsInRange(self: *TextModel, range: Range) !ArrayList(BracketPairInfo) {
        return self._bracketPairs.getBracketPairsInRange(range);
    }

    pub fn getBracketPairsInRangeWithMinIndentation(
        self: *TextModel,
        range: Range,
    ) !ArrayList(BracketPairWithMinIndentationInfo) {
        return self._bracketPairs.getBracketPairsInRangeWithMinIndentation(range);
    }

    pub fn getBracketsInRange(self: *TextModel, range: Range, onlyColorized: bool) !ArrayList(BracketInfo) {
        return self._bracketPairs.getBracketsInRange(range, onlyColorized);
    }

    pub fn hasUnmatchedClosingBracketAfter(self: *TextModel, position: Position, openingBracket: []const u8) bool {
        return self._bracketPairs.hasUnmatchedClosingBracketAfter(position, openingBracket);
    }

    pub fn getLanguageIdAtPosition(self: *TextModel, lineNumber: usize, column: usize) []const u8 {
        return self._tokenizationTextModelPart.getLanguageIdAtPosition(lineNumber, column);
    }

    pub fn getWordAtPosition(self: *TextModel, position: Position) ?WordAtPosition {
        return self._tokenizationTextModelPart.getWordAtPosition(position);
    }

    pub fn getWordUntilPosition(self: *TextModel, position: Position) WordAtPosition {
        return self._tokenizationTextModelPart.getWordUntilPosition(position);
    }
    //#endregion
};

fn createTestTextModel(allocator: Allocator, text: []const u8, undoRedoService: *UndoRedoService) !*TextModel {
    var reader = Io.Reader.fixed(text);

    // The language service outlives individual test helpers and is not owned
    // by the model, so use the page allocator to keep it out of the testing
    // allocator's leak accounting.
    const codec = try std.heap.page_allocator.create(LanguageIdCodec);
    codec.* = try LanguageIdCodec.init(std.heap.page_allocator);
    var languageService = LanguageService.init(std.heap.page_allocator, codec);
    var languageConfigurationService = try LanguageConfigurationService.init(std.heap.page_allocator, &languageService);

    return try TextModel.init(
        allocator,
        std.testing.io,
        &reader,
        "",
        .{
            .tabSize = 4,
            .indentSize = .{ .number = 4 },
            .insertSpaces = true,
            .detectIndentation = true,
            .trimAutoWhitespace = true,
            .defaultEOL = .LF,
            .isForSimpleWidget = false,
            .largeFileOptimizations = false,
            .bracketPairColorizationOptions = .{
                .enabled = false,
                .independentColorPoolPerBracketType = false,
            },
        },
        null,
        undoRedoService,
        &languageService,
        &languageConfigurationService,
    );
}

fn makeOwnedContentChangedEvent(allocator: Allocator, text: []const u8) !ModelContentChangedEvent {
    var changes: std.ArrayList(ModelContentChange) = .empty;
    errdefer {
        for (changes.items) |*change| change.deinit();
        changes.deinit(allocator);
    }
    try changes.ensureTotalCapacity(allocator, 1);

    var owned_text: std.ArrayList(u8) = .empty;
    errdefer owned_text.deinit(allocator);
    try owned_text.appendSlice(allocator, text);

    changes.appendAssumeCapacity(.{
        .range = Range.init(1, 1, 1, 1),
        .rangeOffset = 0,
        .rangeLength = 0,
        .text = String.initOwned(allocator, owned_text),
    });
    return .{
        .changes = changes,
        .eol = .LF,
        .versionId = 1,
        .isUndoing = false,
        .isRedoing = false,
        .isFlush = false,
        .isEolChange = false,
    };
}

test "TextModel.init" {
    const allocator = std.testing.allocator;
    const text = "Hello, world!";
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, text, &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();
}

test "TextModel.init: mixed EOLs are normalized so line lengths match line content" {
    const allocator = std.testing.allocator;
    // The first and last lines end in CRLF, the middle line in LF. Upstream
    // normalizes such a buffer to its predominant EOL on load; `getLineLength`
    // and `getLineContent` must agree afterwards, otherwise the token store
    // reports "Token length and text length do not match!".
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "abc\r\ndef\nghi\r\n", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    try std.testing.expectEqual(EOL.CRLF, textModel.getEOL());
    try std.testing.expectEqual(@as(usize, 4), textModel.getLineCount());

    const expected = [_][]const u8{ "abc", "def", "ghi", "" };
    for (expected, 1..) |want, lineNumber| {
        const content = try textModel.getLineContent(lineNumber);
        defer content.deinit();
        try std.testing.expectEqualStrings(want, content.items);
        try std.testing.expectEqual(want.len, textModel.getLineLength(lineNumber));
    }

    // The buffer, not just the line lengths, is normalized to the predominant
    // EOL (CRLF here: two CRLF lines against one LF line).
    const value = try textModel.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("abc\r\ndef\r\nghi\r\n", value.items);
}

test "TextModel.init: mixed EOLs with an LF majority normalize to LF" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "abc\ndef\r\nghi\n", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    try std.testing.expectEqual(EOL.LF, textModel.getEOL());
    const expected = [_][]const u8{ "abc", "def", "ghi", "" };
    for (expected, 1..) |want, lineNumber| {
        const content = try textModel.getLineContent(lineNumber);
        defer content.deinit();
        try std.testing.expectEqualStrings(want, content.items);
        try std.testing.expectEqual(want.len, textModel.getLineLength(lineNumber));
    }
}

test "TextModel._isValidPosition" {
    const allocator = std.testing.allocator;
    const text = "你好, world!";
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, text, &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();
    try std.testing.expect(!textModel._isValidPosition(0, 1, .Relaxed));
    try std.testing.expect(textModel._isValidPosition(1, 2, .Relaxed));
    try std.testing.expect(textModel._isValidPosition(1, text.len + 1, .Relaxed));
    try std.testing.expect(!textModel._isValidPosition(1, text.len + 2, .Relaxed));
    try std.testing.expect(!textModel._isValidPosition(1, 2, .Strict));
    try std.testing.expect(!textModel._isValidPosition(1, 3, .Strict));
    try std.testing.expect(textModel._isValidPosition(1, 4, .Strict));
    try std.testing.expect(!textModel._isValidPosition(1, 5, .Strict));
    try std.testing.expect(!textModel._isValidPosition(1, 6, .Strict));
    try std.testing.expect(textModel._isValidPosition(1, 7, .Strict));
    try std.testing.expect(textModel._isValidPosition(1, 8, .Strict));
}

test "TextModel.validatePosition" {
    const allocator = std.testing.allocator;
    const text = "你好, world!";
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, text, &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    try std.testing.expectEqual(Position.init(1, 1), textModel.validatePosition(Position.init(1, 0)));
    try std.testing.expectEqual(Position.init(1, 1), textModel.validatePosition(Position.init(1, 1)));
    try std.testing.expectEqual(Position.init(1, 1), textModel.validatePosition(Position.init(1, 2)));
    try std.testing.expectEqual(Position.init(1, 1), textModel.validatePosition(Position.init(1, 3)));
    try std.testing.expectEqual(Position.init(1, 4), textModel.validatePosition(Position.init(1, 4)));
    try std.testing.expectEqual(Position.init(1, 4), textModel.validatePosition(Position.init(1, 5)));
    try std.testing.expectEqual(Position.init(1, 4), textModel.validatePosition(Position.init(1, 6)));
    try std.testing.expectEqual(Position.init(1, 7), textModel.validatePosition(Position.init(1, 7)));
    try std.testing.expectEqual(Position.init(1, 8), textModel.validatePosition(Position.init(1, 8)));
    try std.testing.expectEqual(Position.init(1, 9), textModel.validatePosition(Position.init(1, 9)));
    try std.testing.expectEqual(Position.init(1, text.len + 1), textModel.validatePosition(Position.init(1, 100)));
}

test "TextModel.validateRange" {
    const allocator = std.testing.allocator;
    const text = "你好, world!";
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, text, &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    try std.testing.expectEqualDeep(Range.init(1, 1, 1, text.len + 1), textModel.validateRange(Range.init(1, 1, 1, 100)));
    try std.testing.expectEqualDeep(Range.init(1, 1, 1, 4), textModel.validateRange(Range.init(1, 1, 1, 2)));
    try std.testing.expectEqualDeep(Range.init(1, 1, 1, 7), textModel.validateRange(Range.init(1, 2, 1, 5)));

    // A endpoint that is already on a code-point boundary is not expanded.
    var asciiUndo = UndoRedoService.init(allocator);
    defer asciiUndo.deinit();
    var asciiModel = try createTestTextModel(allocator, "abc", &asciiUndo);
    defer allocator.destroy(asciiModel);
    defer asciiModel.deinit();
    try std.testing.expectEqualDeep(Range.init(1, 1, 1, 2), asciiModel.validateRange(Range.init(1, 0, 1, 2)));

    // A collapsed range inside a multibyte code point moves before it.
    try std.testing.expectEqualDeep(Range.init(1, 1, 1, 1), textModel.validateRange(Range.init(1, 2, 1, 2)));
}

test "TextModel.applyEdits" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "Hello, world!", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    var ops = [_]IdentifiedSingleEditOperation{
        .init(Range.init(1, 1, 1, 6), .initBorrowed("yo")),
    };
    _ = try textModel.applyEdits(&ops, false);

    const line = try textModel.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("yo, world!", line.items);
}

test "TextModel.pushEditOperations" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "Hello, world!", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    var opts = [_]IdentifiedSingleEditOperation{
        .init(Range.init(1, 1, 1, 6), String.initBorrowed("yo")),
    };
    var group = UndoRedoGroup.init();
    _ = try textModel.pushEditOperations(null, &opts, null, &group);

    const line = try textModel.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("yo, world!", line.items);
    try textModel.undo();
    const line1 = try textModel.getLineContent(1);
    defer line1.deinit();
    try std.testing.expectEqualStrings("Hello, world!", line1.items);

    try textModel.redo();
    const line2 = try textModel.getLineContent(1);
    defer line2.deinit();
    try std.testing.expectEqualStrings("yo, world!", line2.items);
}

test "TextModel content change text survives deferred emit" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "Hello, world!", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    const Listener = struct {
        var seen: bool = false;

        fn onDidChangeContent(event: InternalModelContentChangeEvent, ctx: void) !void {
            _ = ctx;
            try std.testing.expectEqual(@as(usize, 1), event.contentChangedEvent.changes.items.len);
            try std.testing.expectEqualStrings("yo", event.contentChangedEvent.changes.items[0].text.items);
            seen = true;
        }
    };
    Listener.seen = false;
    try textModel.onDidChangeContentWithContext({}, Listener.onDidChangeContent);

    var ops = [_]IdentifiedSingleEditOperation{
        .init(Range.init(1, 1, 1, 6), String.initBorrowed("yo")),
    };
    _ = try textModel.pushEditOperations(null, &ops, null, null);

    try std.testing.expect(Listener.seen);
}

test "DidChangeContentEmitter merges deferred content changes" {
    const allocator = std.testing.allocator;
    var emitter = DidChangeContentEmitter.init(allocator);
    defer emitter.deinit();

    const Listener = struct {
        fn onDidChangeContent(event: InternalModelContentChangeEvent, ctx: void) !void {
            _ = ctx;
            try std.testing.expectEqual(@as(usize, 2), event.contentChangedEvent.changes.items.len);
            try std.testing.expectEqualStrings("a", event.contentChangedEvent.changes.items[0].text.items);
            try std.testing.expectEqualStrings("b", event.contentChangedEvent.changes.items[1].text.items);
        }
    };
    try emitter.slowEvent({}, Listener.onDidChangeContent);

    emitter.beginDeferredEmit();
    try emitter.fire(InternalModelContentChangeEvent.init(
        ModelRawContentChangedEvent.init(.empty, 1, false, false),
        try makeOwnedContentChangedEvent(allocator, "a"),
    ));
    try emitter.fire(InternalModelContentChangeEvent.init(
        ModelRawContentChangedEvent.init(.empty, 2, false, false),
        try makeOwnedContentChangedEvent(allocator, "b"),
    ));
    emitter.endDeferredEmit(null);
}

test "deferred content listeners receive each raw line as it was edited" {
    const allocator = std.testing.allocator;
    var undo = UndoRedoService.init(allocator);
    defer undo.deinit();
    const model = try createTestTextModel(allocator, "ab", &undo);
    defer allocator.destroy(model);
    defer model.deinit();

    var label = "old".*;
    var class = "one".*;
    var options = ModelDecorationOptions.init("deferred injection", .NeverGrowsWhenTypingAtEdges);
    options.after = .{
        .content = &label,
        .inlineClassName = &class,
        .inlineClassNameAffectsLetterSpacing = false,
        .attachedData = null,
        .cursorStops = null,
    };
    const ids = try model.deltaDecorations(&.{}, &.{.{ .range = Range.init(1, 1, 1, 2), .options = &options }}, 0);
    defer allocator.free(ids);

    var delivered = false;
    try model.onDidChangeContentWithContext(&delivered, struct {
        fn listen(event: InternalModelContentChangeEvent, success: *bool) !void {
            const changes = event.rawContentChangedEvent.changes.items;
            try std.testing.expectEqual(2, changes.len);
            try std.testing.expectEqualStrings("aXb", changes[0].lineChanged.detail.items);
            try std.testing.expectEqualStrings("aXYb", changes[1].lineChanged.detail.items);
            const first = changes[0].lineChanged.injectedText.?[0].options;
            const second = changes[1].lineChanged.injectedText.?[0].options;
            try std.testing.expectEqualStrings("old", first.content);
            try std.testing.expectEqualStrings("one", first.inlineClassName.?);
            try std.testing.expectEqualStrings("new", second.content);
            try std.testing.expectEqualStrings("two", second.inlineClassName.?);
            success.* = true;
        }
    }.listen);

    model._eventEmitter.beginDeferredEmit();
    var first = [_]IdentifiedSingleEditOperation{.init(Range.init(1, 2, 1, 2), String.initBorrowed("X"))};
    _ = try model.applyEdits(&first, false);
    label = "new".*;
    class = "two".*;
    var second = [_]IdentifiedSingleEditOperation{.init(Range.init(1, 3, 1, 3), String.initBorrowed("Y"))};
    _ = try model.applyEdits(&second, false);
    try std.testing.expect(!delivered);
    model._eventEmitter.endDeferredEmit(null);
    try std.testing.expect(delivered);
}

test "UndoRedoService.restoreSnapshot keeps the recorded elements" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "a", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    for ([_][]const u8{ "b", "c", "d" }) |text| {
        var ops = [_]IdentifiedSingleEditOperation{
            .init(Range.init(1, 2, 1, 2), String.initBorrowed(text)),
        };
        _ = try textModel.pushEditOperations(null, &ops, null, null);
        textModel.pushStackElement();
    }

    var snapshot = try undoRedoService.createSnapshot(textModel.uri());
    defer snapshot.deinit();

    // Restoring the snapshot from a split past/future state must keep the
    // chronological element order and not drop the redo side.
    try textModel.undo();
    try textModel.undo();
    var future_snapshot = try undoRedoService.createSnapshot(textModel.uri());
    defer future_snapshot.deinit();
    try undoRedoService.restoreSnapshot(future_snapshot);
    var split_elements = try undoRedoService.getElements(textModel.uri());
    defer split_elements.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), split_elements.past.len);
    try std.testing.expectEqual(@as(usize, 2), split_elements.future.len);
    try textModel.redo();
    try textModel.redo();

    // Move one element into the future and then back before restoring the
    // snapshot: all three elements still match, so the stack must be intact.
    try textModel.undo();
    try textModel.redo();
    try undoRedoService.restoreSnapshot(snapshot);
    var elements = try undoRedoService.getElements(textModel.uri());
    defer elements.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), elements.past.len);
    try std.testing.expectEqual(@as(usize, 0), elements.future.len);

    // A new edit is not part of the snapshot and gets dropped by a restore.
    var ops = [_]IdentifiedSingleEditOperation{
        .init(Range.init(1, 2, 1, 2), String.initBorrowed("e")),
    };
    _ = try textModel.pushEditOperations(null, &ops, null, null);
    textModel.pushStackElement();
    try undoRedoService.restoreSnapshot(snapshot);
    var restored = try undoRedoService.getElements(textModel.uri());
    defer restored.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), restored.past.len);
    try std.testing.expectEqual(@as(usize, 0), restored.future.len);
}

test "TextModel.clearUndoRedo drops the history" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "hello", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    var ops = [_]IdentifiedSingleEditOperation{
        .init(Range.init(1, 6, 1, 6), String.initBorrowed("!")),
    };
    _ = try textModel.pushEditOperations(null, &ops, null, null);
    try std.testing.expect(try textModel.canUndo());

    textModel.clearUndoRedo();
    try std.testing.expect(!try textModel.canUndo());
    try std.testing.expect(!try textModel.canRedo());
}

test "TextModel.pushEditOperations: multi-line batch maps raw line changes" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "a\nb\nc\nd", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    // The first edit removes a line and the second one changes the then-last
    // line: the raw change line number differs from the old model line, which
    // used to throw while applying the batch and lose the undo entry.
    var ops = [_]IdentifiedSingleEditOperation{
        .init(Range.init(1, 1, 2, 1), null),
        .init(Range.init(4, 2, 4, 2), String.initBorrowed("X")),
    };
    _ = try textModel.pushEditOperations(null, &ops, null, null);

    const after = try textModel.getValue(.LF, false);
    defer after.deinit();
    try std.testing.expectEqualStrings("b\nc\ndX", after.items);

    try textModel.undo();
    const undone = try textModel.getValue(.LF, false);
    defer undone.deinit();
    try std.testing.expectEqualStrings("a\nb\nc\nd", undone.items);

    try textModel.redo();
    const redone = try textModel.getValue(.LF, false);
    defer redone.deinit();
    try std.testing.expectEqualStrings("b\nc\ndX", redone.items);
}

test "TextModel.pushEOL is undoable" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "a\r\nb", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();
    try std.testing.expectEqual(EOL.CRLF, textModel.getEOL());

    try textModel.pushEOL(.LF);
    try std.testing.expectEqual(EOL.LF, textModel.getEOL());
    const changed = try textModel.getValue(.TextDefined, false);
    defer changed.deinit();
    try std.testing.expectEqualStrings("a\nb", changed.items);

    try textModel.undo();
    try std.testing.expectEqual(EOL.CRLF, textModel.getEOL());
    const undone = try textModel.getValue(.TextDefined, false);
    defer undone.deinit();
    try std.testing.expectEqualStrings("a\r\nb", undone.items);

    try textModel.redo();
    try std.testing.expectEqual(EOL.LF, textModel.getEOL());
}

test "TextModel.pushEditOperations: lone CR before CRLF is normalized" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "a\r\nb", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();
    try std.testing.expectEqual(EOL.CRLF, textModel.getEOL());

    // The replacement ends with a lone CR at the end of line 1. It must not
    // be inserted before the existing CRLF.
    var ops = [_]IdentifiedSingleEditOperation{
        .init(Range.init(1, 2, 1, 2), String.initBorrowed("x\r")),
    };
    _ = try textModel.pushEditOperations(null, &ops, null, null);

    const after = try textModel.getValue(.TextDefined, false);
    defer after.deinit();
    try std.testing.expectEqualStrings("ax\r\nb", after.items);

    try textModel.undo();
    const undone = try textModel.getValue(.TextDefined, false);
    defer undone.deinit();
    try std.testing.expectEqualStrings("a\r\nb", undone.items);
}

pub fn indentOfLine(line: []const u8) usize {
    var indent: usize = 0;
    for (line) |c| {
        if (c == ' ' or c == '\t') {
            indent += 1;
        } else {
            break;
        }
    }
    return indent;
}

fn isNodeInOverviewRuler(node: *IntervalNode) bool {
    return node.options.overviewRuler != null;
}

fn isOptionsInjectedText(options: *const ModelDecorationOptions) bool {
    return options.after != null or options.before != null;
}

fn isNodeInjectedText(node: *IntervalNode) bool {
    return node.options.after != null or node.options.before != null;
}

fn StackFallbackAllocator(comptime size: usize) type {
    return struct {
        buffer: [size]u8 align(16) = undefined,
        fba: std.heap.FixedBufferAllocator = undefined,
        fallback: Allocator,
        initialized: bool = false,

        const Self = @This();

        fn init(fallback: Allocator) Self {
            return .{ .fallback = fallback };
        }

        fn get(self: *Self) Allocator {
            if (!self.initialized) {
                self.fba = std.heap.FixedBufferAllocator.init(&self.buffer);
                self.initialized = true;
            }
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = alloc,
                    .resize = resize,
                    .remap = remap,
                    .free = free,
                },
            };
        }

        fn owns(self: *Self, ptr: [*]u8) bool {
            const start = @intFromPtr(&self.buffer[0]);
            const addr = @intFromPtr(ptr);
            return addr >= start and addr < start + size;
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.fba.allocator().rawAlloc(len, alignment, ret_addr) orelse
                self.fallback.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.owns(buf.ptr)) {
                return self.fba.allocator().rawResize(buf, alignment, new_len, ret_addr);
            }
            return self.fallback.rawResize(buf, alignment, new_len, ret_addr);
        }

        fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.owns(buf.ptr)) {
                return self.fba.allocator().rawRemap(buf, alignment, new_len, ret_addr);
            }
            return self.fallback.rawRemap(buf, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.owns(buf.ptr)) {
                self.fba.allocator().rawFree(buf, alignment, ret_addr);
                return;
            }
            self.fallback.rawFree(buf, alignment, ret_addr);
        }
    };
}

pub const DecorationsTrees = struct {

    // This tree holds decorations that do not show up in the overview ruler.
    _decorationsTree0: IntervalTree,

    // This tree holds decorations that show up in the overview ruler.
    _decorationsTree1: IntervalTree,

    // This tree holds decorations that contain injected text.
    _injectedTextDecorationsTree: IntervalTree,

    // Typed pool for IntervalNode instances so deltaDecorations remove+add churn
    // recycles node slots in O(1) without per-node heap allocations.
    _nodePool: std.heap.MemoryPool(IntervalNode) = .empty,

    allocator: Allocator,

    pub fn init(allocator: Allocator) DecorationsTrees {
        return DecorationsTrees{
            .allocator = allocator,
            ._decorationsTree0 = IntervalTree.init(allocator),
            ._decorationsTree1 = IntervalTree.init(allocator),
            ._injectedTextDecorationsTree = IntervalTree.init(allocator),
        };
    }

    pub fn createNode(self: *DecorationsTrees, id: u64, start: usize, end: usize) !*IntervalNode {
        const node = try self._nodePool.create(self.allocator);
        IntervalNode.initInPlace(node, id, start, end);
        return node;
    }

    pub fn destroyNode(self: *DecorationsTrees, node: *IntervalNode) void {
        self._nodePool.destroy(node);
    }

    fn ensureAllNodesHaveRanges(self: *DecorationsTrees, host: *TextModel) !void {
        var all = try self.getAll(host, 0, false, false, false);
        all.deinit(self.allocator);
    }

    fn _ensureNodesHaveRanges(host: *TextModel, allocator: Allocator, nodes: []const *IntervalNode) !std.ArrayList(ModelDecoration) {
        if (nodes.len == 0) {
            return .empty;
        }
        var result = try std.ArrayList(ModelDecoration).initCapacity(allocator, nodes.len);
        for (nodes) |node| {
            if (node.range == null) {
                node.range = host.getRangeAt(node.cachedAbsoluteStart, node.cachedAbsoluteEnd);
            }
            result.appendAssumeCapacity(ModelDecoration{
                .id = node.id,
                .ownerId = node.ownerId,
                .range = node.range.?,
                .options = node.options,
            });
        }
        return result;
    }

    pub fn getAllInInterval(self: *DecorationsTrees, host: *TextModel, start: usize, end: usize, filterOwnerId: usize, filterOutValidation: bool, onlyMarginDecorations: bool) !std.ArrayList(ModelDecoration) {
        const versionId = host.getVersionId();
        var fallback = StackFallbackAllocator(64 * @sizeOf(*IntervalNode)).init(self.allocator);
        const scratch = fallback.get();
        var result: ArrayList(*IntervalNode) = .empty;
        defer result.deinit(scratch);
        try self._decorationsTree0.intervalSearchInto(scratch, start, end, filterOwnerId, filterOutValidation, @intCast(versionId), onlyMarginDecorations, &result);
        try self._decorationsTree1.intervalSearchInto(scratch, start, end, filterOwnerId, filterOutValidation, @intCast(versionId), onlyMarginDecorations, &result);
        try self._injectedTextDecorationsTree.intervalSearchInto(scratch, start, end, filterOwnerId, filterOutValidation, @intCast(versionId), onlyMarginDecorations, &result);
        return try _ensureNodesHaveRanges(host, self.allocator, result.items);
    }

    pub fn getInjectedTextInInterval(self: *DecorationsTrees, host: *TextModel, start: usize, end: usize, filterOwnerId: usize) !std.ArrayList(ModelDecoration) {
        if (self._injectedTextDecorationsTree.root == @import("intervalTree.zig").SENTINEL) {
            return .empty;
        }
        const versionId = host.getVersionId();
        var fallback = StackFallbackAllocator(32 * @sizeOf(*IntervalNode)).init(self.allocator);
        const scratch = fallback.get();
        var result: ArrayList(*IntervalNode) = .empty;
        defer result.deinit(scratch);
        try self._injectedTextDecorationsTree.intervalSearchInto(scratch, start, end, filterOwnerId, false, @intCast(versionId), false, &result);
        return try _ensureNodesHaveRanges(host, self.allocator, result.items);
    }

    pub fn getAllInjectedText(self: *DecorationsTrees, host: *TextModel, filterOwnerId: usize) !std.ArrayList(ModelDecoration) {
        if (self._injectedTextDecorationsTree.root == @import("intervalTree.zig").SENTINEL) {
            return .empty;
        }
        const versionId = host.getVersionId();
        var searchResult = try self._injectedTextDecorationsTree.search(filterOwnerId, false, versionId, false);
        defer searchResult.deinit(self.allocator);
        var result = try _ensureNodesHaveRanges(host, self.allocator, searchResult.items);
        var write_index: usize = 0;
        for (result.items) |i| {
            if ((i.options.showIfCollapsed orelse false) or !i.range.isEmpty()) {
                result.items[write_index] = i;
                write_index += 1;
            }
        }
        result.shrinkRetainingCapacity(write_index);
        return result;
    }

    pub fn getAllCustomLineHeights(self: *DecorationsTrees, host: *TextModel, filterOwnerId: usize) !std.ArrayList(ModelDecoration) {
        const versionId = host.getVersionId();
        var searchResult = try self._search(filterOwnerId, false, false, versionId, false);
        defer searchResult.deinit(self.allocator);
        var result = try _ensureNodesHaveRanges(host, self.allocator, searchResult.items);
        var write_index: usize = 0;
        for (result.items) |node| {
            if (node.options.lineHeight != null) {
                result.items[write_index] = node;
                write_index += 1;
            }
        }
        result.shrinkRetainingCapacity(write_index);
        return result;
    }

    pub fn getAll(self: *DecorationsTrees, host: *TextModel, filterOwnerId: usize, filterOutValidation: bool, overviewRulerOnly: bool, onlyMarginDecorations: bool) !std.ArrayList(ModelDecoration) {
        const versionId = host.getVersionId();
        var result = try self._search(filterOwnerId, filterOutValidation, overviewRulerOnly, versionId, onlyMarginDecorations);
        defer result.deinit(self.allocator);
        return try _ensureNodesHaveRanges(host, self.allocator, result.items);
    }

    fn _search(self: *DecorationsTrees, filterOwnerId: usize, filterOutValidation: bool, overviewRulerOnly: bool, cachedVersionId: u32, onlyMarginDecorations: bool) !ArrayList(*IntervalNode) {
        var result: ArrayList(*IntervalNode) = .empty;
        errdefer result.deinit(self.allocator);
        if (overviewRulerOnly) {
            try self._decorationsTree1.searchInto(self.allocator, filterOwnerId, filterOutValidation, cachedVersionId, onlyMarginDecorations, &result);
        } else {
            try self._decorationsTree0.searchInto(self.allocator, filterOwnerId, filterOutValidation, cachedVersionId, onlyMarginDecorations, &result);
            try self._decorationsTree1.searchInto(self.allocator, filterOwnerId, filterOutValidation, cachedVersionId, onlyMarginDecorations, &result);
            try self._injectedTextDecorationsTree.searchInto(self.allocator, filterOwnerId, filterOutValidation, cachedVersionId, onlyMarginDecorations, &result);
        }
        return result;
    }

    pub fn collectNodesFromOwner(self: *DecorationsTrees, ownerId: usize) !ArrayList(*IntervalNode) {
        var result: ArrayList(*IntervalNode) = .empty;
        errdefer result.deinit(self.allocator);
        try self._decorationsTree0.collectNodesFromOwnerInto(self.allocator, ownerId, &result);
        try self._decorationsTree1.collectNodesFromOwnerInto(self.allocator, ownerId, &result);
        try self._injectedTextDecorationsTree.collectNodesFromOwnerInto(self.allocator, ownerId, &result);
        return result;
    }

    pub fn collectNodesPostOrder(self: *DecorationsTrees) !ArrayList(*IntervalNode) {
        var result: ArrayList(*IntervalNode) = .empty;
        errdefer result.deinit(self.allocator);
        try self._decorationsTree0.collectNodesPostOrderInto(self.allocator, &result);
        try self._decorationsTree1.collectNodesPostOrderInto(self.allocator, &result);
        try self._injectedTextDecorationsTree.collectNodesPostOrderInto(self.allocator, &result);
        return result;
    }

    pub fn insert(self: *DecorationsTrees, node: *IntervalNode) void {
        if (isNodeInjectedText(node)) {
            self._injectedTextDecorationsTree.insert(node);
        } else if (isNodeInOverviewRuler(node)) {
            self._decorationsTree1.insert(node);
        } else {
            self._decorationsTree0.insert(node);
        }
    }

    pub fn delete(self: *DecorationsTrees, node: *IntervalNode) void {
        if (isNodeInjectedText(node)) {
            self._injectedTextDecorationsTree.delete(node);
        } else if (isNodeInOverviewRuler(node)) {
            self._decorationsTree1.delete(node);
        } else {
            self._decorationsTree0.delete(node);
        }
    }

    pub fn deinit(self: *DecorationsTrees) void {
        const SENTINEL = @import("intervalTree.zig").SENTINEL;
        self._decorationsTree0.root = SENTINEL;
        self._decorationsTree1.root = SENTINEL;
        self._injectedTextDecorationsTree.root = SENTINEL;
        self._nodePool.deinit(self.allocator);
    }

    pub fn getNodeRange(self: *DecorationsTrees, host: *TextModel, node: *IntervalNode) Range {
        const versionId = host.getVersionId();
        if (node.cachedVersionId != versionId) {
            self._resolveNode(node, versionId);
        }
        if (node.range == null) {
            node.range = host.getRangeAt(node.cachedAbsoluteStart, node.cachedAbsoluteEnd);
        }
        return node.range.?;
    }

    fn _resolveNode(self: *DecorationsTrees, node: *IntervalNode, cachedVersionId: u32) void {
        if (isNodeInjectedText(node)) {
            self._injectedTextDecorationsTree.resolveNode(node, cachedVersionId);
        } else if (isNodeInOverviewRuler(node)) {
            self._decorationsTree1.resolveNode(node, cachedVersionId);
        } else {
            self._decorationsTree0.resolveNode(node, cachedVersionId);
        }
    }

    pub fn acceptReplace(self: *DecorationsTrees, offset: usize, length: usize, textLength: usize, forceMoveMarkers: bool) !void {
        try self._decorationsTree0.acceptReplace(offset, length, textLength, forceMoveMarkers);
        try self._decorationsTree1.acceptReplace(offset, length, textLength, forceMoveMarkers);
        try self._injectedTextDecorationsTree.acceptReplace(offset, length, textLength, forceMoveMarkers);
    }
};
pub fn createTextBuffer(allocator: Allocator, source: *Io.Reader, defaultEOL: EOL) !PieceTreeTextBuffer {
    var factory = try createTextBufferFactory(allocator, source);
    defer factory.deinit();
    return try factory.create(defaultEOL);
}

var readerBuffer: [65535]u8 = undefined;
fn createTextBufferFactory(allocator: Allocator, reader: *Io.Reader) !PieceTreeTextBufferFactory {
    var builder = PieceTreeBufferBuilder.init(allocator);
    errdefer builder.deinit();
    while (true) {
        const len = try reader.readSliceShort(&readerBuffer);
        if (len == 0) {
            break;
        }
        try builder.acceptChunk(readerBuffer[0..len]);
    }
    // Upstream `PieceTreeTextBufferBuilder.finish` defaults `normalizeEOL` to
    // true, and `createTextBufferFactory` in `textModel.ts` calls it without
    // arguments. Normalization is what keeps `getLineLength` (one buffer-wide
    // EOL length) consistent with `getLineContent` (each line's own EOL) for
    // files that mix CRLF and LF: without it the two disagree and tokenization
    // reports "Token length and text length do not match!".
    return try builder.finish(true);
}

const LineHeightChangingDecoration = struct {
    ownerId: u64,
    decorationId: u64,
    lineNumber: usize,
    lineHeight: ?usize,

    pub fn toKey(allocator: Allocator, obj: LineHeightChangingDecoration) []const u8 {
        return std.fmt.allocPrint(allocator, "{};{};{}", .{ obj.ownerId, obj.decorationId, obj.lineNumber }) catch unreachable;
    }

    pub fn init(ownerId: u64, decorationId: u64, lineNumber: usize, lineHeight: ?usize) LineHeightChangingDecoration {
        return LineHeightChangingDecoration{
            .ownerId = ownerId,
            .decorationId = decorationId,
            .lineNumber = lineNumber,
            .lineHeight = lineHeight,
        };
    }
};

const DidChangeDecorationsEmitter = struct {
    _actual: Emitter(ModelDecorationsChangedEvent),
    allocator: Allocator,
    _deferredCnt: usize,
    _shouldFireDeferred: bool,
    _affectsMinimap: bool,
    _affectsOverviewRuler: bool,
    _affectedInjectedTextLines: ?Set(usize),
    _affectedLineHeights: ?SetWithKey(LineHeightChangingDecoration),
    _affectsGlyphMargin: bool,
    _affectsLineNumber: bool,

    _model: *anyopaque,
    handleBeforeFire: *const fn (m: *anyopaque, affectedInjectedTextLines: ?Set(usize), affectedLineHeights: ?SetWithKey(LineHeightChangingDecoration)) anyerror!void,

    pub fn init(allocator: Allocator, model: *anyopaque, handleBeforeFire: *const fn (m: *anyopaque, affectedInjectedTextLines: ?Set(usize), affectedLineHeights: ?SetWithKey(LineHeightChangingDecoration)) anyerror!void) DidChangeDecorationsEmitter {
        return DidChangeDecorationsEmitter{
            ._actual = Emitter(ModelDecorationsChangedEvent).init(allocator),
            .allocator = allocator,
            ._deferredCnt = 0,
            ._shouldFireDeferred = false,
            ._affectsMinimap = false,
            ._affectsOverviewRuler = false,
            ._affectsGlyphMargin = false,
            ._affectsLineNumber = false,
            ._model = model,
            .handleBeforeFire = handleBeforeFire,
            ._affectedInjectedTextLines = null,
            ._affectedLineHeights = null,
        };
    }

    pub fn deinit(self: *DidChangeDecorationsEmitter) void {
        self._actual.deinit();
    }

    fn event(self: *DidChangeDecorationsEmitter, callback: fn (ModelDecorationsChangedEvent) void) !void {
        try self._actual.event(callback);
    }

    pub fn eventWithContext(self: *DidChangeDecorationsEmitter, ctx: anytype, callback: fn (ModelDecorationsChangedEvent, @TypeOf(ctx)) anyerror!void) !void {
        try self._actual.event(ctx, callback);
    }

    /// Registers a removable listener. Multiple editors can share a model, so
    /// a closing editor must be able to unregister itself before the model
    /// outlives it.
    pub fn listenWithContext(self: *DidChangeDecorationsEmitter, ctx: anytype, callback: fn (ModelDecorationsChangedEvent, @TypeOf(ctx)) anyerror!void) !Emitter(ModelDecorationsChangedEvent).ListenerId {
        return try self._actual.listen(ctx, callback);
    }

    pub fn unlisten(self: *DidChangeDecorationsEmitter, id: Emitter(ModelDecorationsChangedEvent).ListenerId) void {
        self._actual.unlisten(id);
    }

    pub fn hasListeners(self: *const DidChangeDecorationsEmitter) bool {
        return self._actual.hasListeners();
    }

    pub fn beginDeferredEmit(self: *DidChangeDecorationsEmitter) void {
        self._deferredCnt += 1;
    }

    pub fn endDeferredEmit(self: *DidChangeDecorationsEmitter) void {
        self._deferredCnt -= 1;
        if (self._deferredCnt == 0) {
            if (self._shouldFireDeferred) {
                self.doFire();
            }

            if (self._affectedInjectedTextLines) |*set| {
                set.deinit();
            }
            self._affectedInjectedTextLines = null;
            if (self._affectedLineHeights) |set| {
                var s = set;
                s.deinit();
            }
            self._affectedLineHeights = null;
        }
    }

    pub fn recordLineAffectedByInjectedText(self: *DidChangeDecorationsEmitter, lineNumber: usize) void {
        if (self._affectedInjectedTextLines == null) {
            self._affectedInjectedTextLines = Set(usize).init(self.allocator);
        }
        _ = self._affectedInjectedTextLines.?.add(lineNumber) catch {};
    }

    pub fn recordLineAffectedByLineHeightChange(self: *DidChangeDecorationsEmitter, ownerId: u64, decorationId: u64, lineNumber: usize, lineHeight: ?usize) void {
        if (self._affectedLineHeights == null) {
            self._affectedLineHeights = SetWithKey(LineHeightChangingDecoration).init(self.allocator, LineHeightChangingDecoration.toKey);
        }
        _ = self._affectedLineHeights.?.add(LineHeightChangingDecoration.init(ownerId, decorationId, lineNumber, lineHeight)) catch {};
    }

    pub fn checkAffectedAndFire(self: *DidChangeDecorationsEmitter, options: *ModelDecorationOptions) void {
        self._affectsMinimap = self._affectsMinimap or options.minimap != null;
        self._affectsOverviewRuler = self._affectsOverviewRuler or options.overviewRuler != null;
        self._affectsGlyphMargin = self._affectsGlyphMargin or options.glyphMarginClassName != null;
        self._affectsLineNumber = self._affectsLineNumber or options.lineNumberClassName != null;
        self.tryFire();
    }

    pub fn fire(self: *DidChangeDecorationsEmitter) void {
        self._affectsMinimap = true;
        self._affectsOverviewRuler = true;
        self._affectsGlyphMargin = true;
        self.tryFire();
    }

    pub fn tryFire(self: *DidChangeDecorationsEmitter) void {
        if (self._deferredCnt == 0) {
            self.doFire();
        } else {
            self._shouldFireDeferred = true;
        }
    }

    pub fn doFire(self: *DidChangeDecorationsEmitter) void {
        self.handleBeforeFire(self._model, self._affectedInjectedTextLines, self._affectedLineHeights) catch unreachable;

        const evt: ModelDecorationsChangedEvent = ModelDecorationsChangedEvent{
            .affectsMinimap = self._affectsMinimap,
            .affectsOverviewRuler = self._affectsOverviewRuler,
            .affectsGlyphMargin = self._affectsGlyphMargin,
            .affectsLineNumber = self._affectsLineNumber,
        };
        self._shouldFireDeferred = false;
        self._affectsMinimap = false;
        self._affectsOverviewRuler = false;
        self._affectsGlyphMargin = false;
        self._actual.fire(evt) catch {};
    }
};

pub const DidChangeContentEmitter = struct {
    // Both `fastEvent` and `slowEvent` work the same way and contain the same events, but first we invoke `fastEvent` and then `slowEvent`.
    _fastEmitter: Emitter(InternalModelContentChangeEvent),
    _slowEmitter: Emitter(InternalModelContentChangeEvent),

    _allocator: Allocator,
    _deferredCnt: usize,
    // The deferred event owns both lists until the last listener returns.
    _deferredEvent: ?InternalModelContentChangeEvent,

    pub fn init(allocator: Allocator) DidChangeContentEmitter {
        return DidChangeContentEmitter{
            ._fastEmitter = Emitter(InternalModelContentChangeEvent).init(allocator),
            ._slowEmitter = Emitter(InternalModelContentChangeEvent).init(allocator),
            ._allocator = allocator,
            ._deferredCnt = 0,
            ._deferredEvent = null,
        };
    }

    pub fn deinit(self: *DidChangeContentEmitter) void {
        if (self._deferredEvent) |evt| {
            var e = evt;
            self._deferredEvent = null;
            e.deinit(self._allocator);
        }
        self._fastEmitter.deinit();
        self._slowEmitter.deinit();
    }

    pub fn fastEvent(self: *DidChangeContentEmitter, context: anytype, callback: fn (InternalModelContentChangeEvent, @TypeOf(context)) anyerror!void) !void {
        try self._fastEmitter.event(context, callback);
    }
    pub fn slowEvent(self: *DidChangeContentEmitter, context: anytype, callback: fn (InternalModelContentChangeEvent, @TypeOf(context)) anyerror!void) !void {
        try self._slowEmitter.event(context, callback);
    }

    /// Removable variant of `slowEvent`; used by editor views that can be
    /// destroyed while the shared model stays alive.
    pub fn slowEventId(self: *DidChangeContentEmitter, context: anytype, callback: fn (InternalModelContentChangeEvent, @TypeOf(context)) anyerror!void) !Emitter(InternalModelContentChangeEvent).ListenerId {
        return try self._slowEmitter.listen(context, callback);
    }

    pub fn unlistenSlow(self: *DidChangeContentEmitter, id: Emitter(InternalModelContentChangeEvent).ListenerId) void {
        self._slowEmitter.unlisten(id);
    }

    pub fn hasListeners(self: *const DidChangeContentEmitter) bool {
        return self._fastEmitter.hasListeners() or self._slowEmitter.hasListeners();
    }

    pub fn beginDeferredEmit(self: *DidChangeContentEmitter) void {
        self._deferredCnt += 1;
    }

    pub fn endDeferredEmit(self: *DidChangeContentEmitter, resultingSelection: ?[]Selection) void {
        self._deferredCnt -= 1;
        if (self._deferredCnt == 0) {
            if (self._deferredEvent) |evt| {
                var e = evt;
                e.rawContentChangedEvent.resultingSelection = resultingSelection;
                self._deferredEvent = null;
                self._fastEmitter.fire(e) catch {};
                self._slowEmitter.fire(e) catch {};
                e.deinit(self._allocator);
            }
        }
    }

    /// Takes ownership of both change lists and their payloads on success.
    pub fn fire(self: *DidChangeContentEmitter, event: InternalModelContentChangeEvent) !void {
        if (self._deferredCnt > 0) {
            self._deferredEvent = if (self._deferredEvent) |previous|
                try previous.merge(event, self._allocator)
            else
                event;
            return;
        }
        var e = event;
        defer e.deinit(self._allocator);
        self._fastEmitter.fire(e) catch {};
        self._slowEmitter.fire(e) catch {};
    }
};

// An accessor that can add, change or remove model decorations.
// @internal
pub const ModelDecorationsChangeAccessor = struct {
    model: *TextModel,
    ownerId: usize,

    pub fn init(model: *TextModel, ownerId: usize) ModelDecorationsChangeAccessor {
        return ModelDecorationsChangeAccessor{
            .model = model,
            .ownerId = ownerId,
        };
    }
    // Add a new decoration.
    // @param range Range that this decoration covers.
    // @param options Options associated with this decoration.
    // @return An unique identifier associated with this decoration.
    pub fn addDecoration(self: *ModelDecorationsChangeAccessor, range: Range, options: *ModelDecorationOptions) !u64 {
        const ids = try self.model._deltaDecorationsImpl(self.ownerId, &[_]u64{}, &[_]ModelDeltaDecoration{.{ .range = range, .options = options }});
        return if (ids.len > 0) ids[0] else 0;
    }
    // Change the range that an existing decoration covers.
    // @param id The unique identifier associated with the decoration.
    // @param newRange The new range that this decoration covers.
    pub fn changeDecoration(self: *ModelDecorationsChangeAccessor, id: u64, newRange: Range) void {
        self.model._changeDecorationImpl(self.ownerId, id, newRange);
    }
    // Change the options associated with an existing decoration.
    // @param id The unique identifier associated with the decoration.
    // @param newOptions The new options associated with this decoration.
    pub fn changeDecorationOptions(self: *ModelDecorationsChangeAccessor, id: u64, newOptions: *ModelDecorationOptions) void {
        self.model._changeDecorationOptionsImpl(self.ownerId, id, newOptions);
    }
    // Remove an existing decoration.
    // @param id The unique identifier associated with the decoration.
    pub fn removeDecoration(self: *ModelDecorationsChangeAccessor, id: u64) void {
        self.model._deltaDecorationsImpl(self.ownerId, &[_]u64{id}, &[_]ModelDeltaDecoration{}) catch unreachable;
    }
    // Perform a minimum amount of operations, in order to transform the decorations
    // identified by `oldDecorations` to the decorations described by `newDecorations`
    // and returns the new identifiers associated with the resulting decorations.
    //
    // @param oldDecorations Array containing previous decorations identifiers.
    // @param newDecorations Array describing what decorations should result after the call.
    // @return An array containing the new decorations identifiers.
    pub fn deltaDecorations(self: *ModelDecorationsChangeAccessor, oldDecorations: []const u64, newDecorations: []const ModelDeltaDecoration) ![]u64 {
        if (oldDecorations.len == 0 and newDecorations.len == 0) {
            return &[_]u64{};
        }
        return try self.model._deltaDecorationsImpl(self.ownerId, oldDecorations, newDecorations, false);
    }
};

test "TextModel model decorations: add, query and remove" {
    const allocator = std.testing.allocator;
    const undo_redo = try allocator.create(UndoRedoService);
    defer allocator.destroy(undo_redo);
    undo_redo.* = UndoRedoService.init(allocator);
    defer undo_redo.deinit();

    const model = try createTestTextModel(allocator, "one\ntwo\nthree", undo_redo);
    defer {
        model.deinit();
        allocator.destroy(model);
    }

    var options = ModelDecorationOptions.init("test-decoration", .NeverGrowsWhenTypingAtEdges);
    options.className = "test-decoration";
    options.overviewRuler = .{ .position = .Center, .color = .{ 1, 2, 3 } };

    const ids = try model.deltaDecorations(&.{}, &[_]ModelDeltaDecoration{
        .{ .range = Range.init(2, 1, 2, 2), .options = &options },
    }, 7);
    defer allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqual(Range.init(2, 1, 2, 2), model.getDecorationRange(ids[0]).?);

    const all = try model.getAllDecorations(7, false);
    defer allocator.free(all);
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqualStrings("test-decoration", all[0].options.className.?);

    const overview = try model.getOverviewRulerDecorations(7, false);
    defer allocator.free(overview);
    try std.testing.expectEqual(@as(usize, 1), overview.len);
    try std.testing.expectEqual([3]u8{ 1, 2, 3 }, overview[0].options.overviewRuler.?.color.?);

    try model.removeAllDecorationsWithOwnerId(7);
    const empty = try model.getAllDecorations(7, false);
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "TextModel.removeUnusualLineTerminators removes LS and PS" {
    const allocator = std.testing.allocator;
    const TestModel = @import("../../test/common/port/testSupport.zig").TestModel;

    var test_model = try TestModel.init(allocator, "a\u{2028}b\u{2029}c", "plaintext");
    defer test_model.deinit();

    try test_model.model.removeUnusualLineTerminators(null);

    var content = try test_model.model.getLineContent(1);
    defer content.deinit();
    try std.testing.expectEqualStrings("abc", content.items);
}

test "TextModel.setEOL keeps decorations with shifted deltas" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "0123456789 abcdefghij ABCDEFGHIJ", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    var decorations = [_]ModelDeltaDecoration{
        .{ .range = Range.init(1, 5, 1, 10), .options = @constCast(TRACKED_RANGE_OPTIONS[1]) },
        .{ .range = Range.init(1, 15, 1, 20), .options = @constCast(TRACKED_RANGE_OPTIONS[1]) },
        .{ .range = Range.init(1, 25, 1, 30), .options = @constCast(TRACKED_RANGE_OPTIONS[1]) },
    };
    const ids = try textModel.deltaDecorations(&.{}, &decorations, 1);
    defer allocator.free(ids);

    // Delete text before the decorations so their cached deltas differ from
    // their relative starts, then change the EOL. Upstream's delta is signed.
    var ops = [_]IdentifiedSingleEditOperation{
        .init(Range.init(1, 1, 1, 4), null),
    };
    _ = try textModel.applyEdits(&ops, false);

    try textModel.setEOL(.CRLF);

    const all = try textModel.getAllDecorations(0, false);
    defer allocator.free(all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    var content = try textModel.getLineContent(1);
    defer content.deinit();
    try std.testing.expectEqualStrings("3456789 abcdefghij ABCDEFGHIJ", content.items);
}

test "TextModel.setEOL resets the change cursor before the next insert" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "a\nb", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    var append_ops = [_]IdentifiedSingleEditOperation{
        .init(Range.init(2, 2, 2, 2), String.initBorrowed("y")),
    };
    _ = try textModel.applyEdits(&append_ops, false);
    try textModel.setEOL(.CRLF);

    var insert_ops = [_]IdentifiedSingleEditOperation{
        .init(Range.init(1, 1, 1, 1), String.initBorrowed("x")),
    };
    _ = try textModel.applyEdits(&insert_ops, false);

    const content = try textModel.getValue(.CRLF, false);
    defer content.deinit();
    try std.testing.expectEqualStrings("xa\r\nby", content.items);
}

test "TextModel.getOffsetAt clamps relaxed positions" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "abc\ndef", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    try std.testing.expectEqual(@as(usize, 3), textModel.getOffsetAt(Position.init(1, 100)));
    try std.testing.expectEqual(@as(usize, 0), textModel.getOffsetAt(Position.init(0, 5)));
    try std.testing.expectEqual(@as(usize, 7), textModel.getOffsetAt(Position.init(9, 9)));
}

test "TextModel.getLinesDecorations clamps the end line for its column" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "a\nb", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    const decorations = try textModel.getLinesDecorations(0, 99, 0, false, false);
    defer allocator.free(decorations);
    try std.testing.expectEqual(@as(usize, 0), decorations.len);
}

test "TextModel normalizes decoration options" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "abc", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    var options = ModelDecorationOptions.init("test", .NeverGrowsWhenTypingAtEdges);
    options.stickiness = null;
    options.zIndex = null;
    options.lineHeight = 400;
    var decorations = [_]ModelDeltaDecoration{
        .{ .range = Range.init(1, 1, 1, 2), .options = &options },
    };
    const ids = try textModel.deltaDecorations(&.{}, &decorations, 1);
    defer allocator.free(ids);

    const normalized = textModel.getDecorationOptions(ids[0]).?;
    try std.testing.expectEqual(TrackedRangeStickiness.AlwaysGrowsWhenTypingAtEdges, normalized.stickiness.?);
    try std.testing.expectEqual(@as(usize, 0), normalized.zIndex.?);
    try std.testing.expectEqual(@as(?usize, 300), normalized.lineHeight);
}

test "TextModel: getFontDecorationsInRange filters affectsFont" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();
    var textModel = try createTestTextModel(allocator, "abcdef", &undoRedoService);
    defer allocator.destroy(textModel);
    defer textModel.deinit();

    var font_options = ModelDecorationOptions.init("font", .NeverGrowsWhenTypingAtEdges);
    font_options.affectsFont = true;
    var plain_options = ModelDecorationOptions.init("plain", .NeverGrowsWhenTypingAtEdges);
    var decorations = [_]ModelDeltaDecoration{
        .{ .range = Range.init(1, 1, 1, 3), .options = &font_options },
        .{ .range = Range.init(1, 3, 1, 5), .options = &plain_options },
    };
    const ids = try textModel.deltaDecorations(&.{}, &decorations, 1);
    defer allocator.free(ids);

    const found = try textModel.getFontDecorationsInRange(Range.init(1, 1, 1, 6), 0);
    defer allocator.free(found);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(ids[0], found[0].id);
}

test "TextModel: isDominatedByLongLines inspects every line including the last" {
    const allocator = std.testing.allocator;
    var undoRedoService = UndoRedoService.init(allocator);
    defer undoRedoService.deinit();

    const long_line = try allocator.alloc(u8, LONG_LINE_BOUNDARY);
    defer allocator.free(long_line);
    @memset(long_line, 'a');

    var single = try createTestTextModel(allocator, long_line, &undoRedoService);
    defer allocator.destroy(single);
    defer single.deinit();
    try std.testing.expect(single.isDominatedByLongLines());

    const two_lines = try std.fmt.allocPrint(allocator, "short\n{s}", .{long_line});
    defer allocator.free(two_lines);
    var multi = try createTestTextModel(allocator, two_lines, &undoRedoService);
    defer allocator.destroy(multi);
    defer multi.deinit();
    try std.testing.expect(multi.isDominatedByLongLines());
}
