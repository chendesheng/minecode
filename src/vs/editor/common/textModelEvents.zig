// Port of `src/vs/editor/common/textModelEvents.ts`.
// Raw changes retain owned text snapshots for deferred Zig listeners. Views
// read the model at the post-edit coordinates before events are merged.
const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const Range = @import("./core/range.zig").Range;
const Selection = @import("./core/selection.zig").Selection;
const InjectedTextOptions = @import("./model.zig").InjectedTextOptions;
const ModelDecoration = @import("./model.zig").ModelDecoration;
const EOL = @import("./core/misc/eolCounter.zig").EOL;
const String = @import("../../base/common/strings.zig").String;

// An event describing that the current language associated with a model has changed.
pub const ModelLanguageChangedEvent = struct {
    // Previous language
    oldLanguage: []const u8,
    // New language
    newLanguage: []const u8,
    // Source of the call that caused the event.
    source: []const u8,
};

// An event describing that the language configuration associated with a model has changed.
pub const ModelLanguageConfigurationChangedEvent = struct {};

pub const ModelContentChange = struct {
    range: Range,
    rangeOffset: usize,
    rangeLength: usize,
    text: String,

    pub fn deinit(self: *ModelContentChange) void {
        self.text.deinit();
    }
};

// An event describing a change in the text of a model.
pub const ModelContentChangedEvent = struct {
    // The changes are ordered from the end of the document to the beginning, so they should be safe to apply in sequence.
    changes: std.ArrayList(ModelContentChange),
    // The (new) end-of-line character.
    eol: EOL,
    // The new version id the model has transitioned to.
    versionId: i64,
    // Flag that indicates that this event was generated while undoing.
    isUndoing: bool,
    // Flag that indicates that this event was generated while redoing.
    isRedoing: bool,
    // Flag that indicates that all decorations were lost with this edit.
    // The model has been reset to a new value.
    isFlush: bool,
    // Flag that indicates that this event describes an eol change.
    isEolChange: bool,

    pub fn deinit(self: *ModelContentChangedEvent, allocator: Allocator) void {
        for (self.changes.items) |*change| {
            change.deinit();
        }
        self.changes.deinit(allocator);
    }

    /// Owned snapshot for a deferred public model event. Listeners receive
    /// borrowed fields, so the outgoing-event queue owns this copy until it
    /// has fired.
    pub fn clone(self: ModelContentChangedEvent, allocator: Allocator) !ModelContentChangedEvent {
        var result = self;
        result.changes = try std.ArrayList(ModelContentChange).initCapacity(allocator, self.changes.items.len);
        errdefer {
            for (result.changes.items) |*change| change.deinit();
            result.changes.deinit(allocator);
        }
        for (self.changes.items) |change| {
            var copy = change;
            copy.text = try String.dupe(allocator, change.text.items);
            result.changes.appendAssumeCapacity(copy);
        }
        return result;
    }
};

// An event describing that model decorations have changed.
pub const ModelDecorationsChangedEvent = struct {
    affectsMinimap: bool,
    affectsOverviewRuler: bool,
    affectsGlyphMargin: bool,
    affectsLineNumber: bool,
};

pub const ModelTokensChangedRange = struct {
    // The start of the range (inclusive)
    fromLineNumber: usize,
    // The end of the range (inclusive)
    toLineNumber: usize,
};

// An event describing that some ranges of lines have been tokenized (their tokens have changed).
// @internal
pub const ModelTokensChangedEvent = struct {
    semanticTokensApplied: bool,
    ranges: []ModelTokensChangedRange,
};

pub const ModelOptionsChangedEvent = struct {
    tabSize: bool,
    indentSize: bool,
    insertSpaces: bool,
    trimAutoWhitespace: bool,
};

pub const RawContentChangedType = enum(u8) {
    flush = 1,
    lineChanged = 2,
    linesDeleted = 3,
    linesInserted = 4,
    eolChanged = 5,
};

// An event describing that a model has been reset to a new value.
pub const ModelRawFlush = struct {
    pub fn init() ModelRawFlush {
        return ModelRawFlush{};
    }
};

// Represents text injected on a line
pub const LineInjectedText = struct {
    ownerId: usize,
    lineNumber: usize,
    column: usize,
    options: InjectedTextOptions,
    order: usize,

    /// Caller owns the returned source with the injections applied.
    pub fn applyInjectedText(allocator: Allocator, line_text: []const u8, injected_texts: []const LineInjectedText) ![]u8 {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        var last_offset: usize = 0;
        for (injected_texts) |injected| {
            const offset = @min(injected.column -| 1, line_text.len);
            try result.appendSlice(allocator, line_text[last_offset..offset]);
            try result.appendSlice(allocator, injected.options.content);
            last_offset = offset;
        }
        try result.appendSlice(allocator, line_text[last_offset..]);
        return result.toOwnedSlice(allocator);
    }

    /// Deferred listeners can outlive the decoration strings. attachedData
    /// retains the provider's opaque identity, as in the model decoration.
    pub fn cloneForEvent(allocator: Allocator, injected: []const LineInjectedText) ![]LineInjectedText {
        const copy = try allocator.alloc(LineInjectedText, injected.len);
        errdefer allocator.free(copy);
        var initialized: usize = 0;
        errdefer for (copy[0..initialized]) |item| item.freeEventStrings(allocator);
        for (injected, copy) |source, *item| {
            item.* = source;
            item.options.content = try allocator.dupe(u8, source.options.content);
            errdefer allocator.free(item.options.content);
            if (source.options.inlineClassName) |class| {
                item.options.inlineClassName = try allocator.dupe(u8, class);
                errdefer allocator.free(item.options.inlineClassName.?);
            }
            if (source.options.tokens) |tokens| {
                item.options.tokens = try allocator.dupe(@TypeOf(tokens[0]), tokens);
                errdefer allocator.free(item.options.tokens.?);
            }
            initialized += 1;
        }
        return copy;
    }

    fn freeEventStrings(self: LineInjectedText, allocator: Allocator) void {
        allocator.free(self.options.content);
        if (self.options.inlineClassName) |class| allocator.free(class);
        if (self.options.tokens) |tokens| allocator.free(tokens);
    }

    pub fn freeEventCopy(allocator: Allocator, copy: []const LineInjectedText) void {
        for (copy) |item| item.freeEventStrings(allocator);
        allocator.free(copy);
    }

    pub fn fromDecorations(allocator: Allocator, decorations: []const ModelDecoration) !ArrayList(LineInjectedText) {
        var result: ArrayList(LineInjectedText) = .empty;
        errdefer result.deinit(allocator);
        for (decorations) |decoration| {
            if (decoration.options.before) |before| {
                if (before.content.len > 0) {
                    try result.append(allocator, LineInjectedText{
                        .ownerId = decoration.ownerId,
                        .lineNumber = decoration.range.startLineNumber,
                        .column = decoration.range.startColumn,
                        .options = before,
                        .order = 0,
                    });
                }
            }
            if (decoration.options.after) |after| {
                if (after.content.len > 0) {
                    try result.append(allocator, LineInjectedText{
                        .ownerId = decoration.ownerId,
                        .lineNumber = decoration.range.endLineNumber,
                        .column = decoration.range.endColumn,
                        .options = after,
                        .order = 1,
                    });
                }
            }
        }
        std.sort.heap(LineInjectedText, result.items, {}, struct {
            fn lessThan(context: void, a: LineInjectedText, b: LineInjectedText) bool {
                _ = context;
                if (a.lineNumber == b.lineNumber) {
                    if (a.column == b.column) {
                        return a.order < b.order;
                    }
                    return a.column < b.column;
                }
                return a.lineNumber < b.lineNumber;
            }
        }.lessThan);
        return result;
    }

    pub fn init(
        ownerId: usize,
        lineNumber: usize,
        column: usize,
        options: InjectedTextOptions,
        order: usize,
    ) LineInjectedText {
        return LineInjectedText{
            .ownerId = ownerId,
            .lineNumber = lineNumber,
            .column = column,
            .options = options,
            .order = order,
        };
    }

    pub fn withText(self: LineInjectedText, text: []const u8) LineInjectedText {
        var options = self.options;
        options.content = text;
        return LineInjectedText.init(self.ownerId, self.lineNumber, self.column, options, self.order);
    }
};

// An event describing that a line has changed in a model.
pub const ModelRawLineChanged = struct {
    // The line that has changed.
    lineNumber: usize,
    lineNumberPostEdit: usize,
    // The new value of the line.
    detail: String,
    // The injected text on the line.
    injectedText: ?[]const LineInjectedText,
    /// The port stores an owned copy in deferred events; upstream relies on GC.
    injected_text_allocator: ?Allocator = null,

    pub fn init(lineNumber: usize, lineNumberPostEdit: usize, detail: String, injectedText: ?[]const LineInjectedText) ModelRawLineChanged {
        return ModelRawLineChanged{
            .lineNumber = lineNumber,
            .lineNumberPostEdit = lineNumberPostEdit,
            .detail = detail,
            .injectedText = injectedText,
        };
    }

    pub fn deinit(self: *const ModelRawLineChanged) void {
        if (self.injected_text_allocator) |alloc| {
            if (self.injectedText) |injected| LineInjectedText.freeEventCopy(alloc, injected);
        }
        self.detail.deinit();
    }
};

// An event describing that line(s) have been deleted in a model.
// @internal
pub const ModelRawLinesDeleted = struct {
    // At what line the deletion began (inclusive).
    fromLineNumber: usize,
    // At what line the deletion stopped (inclusive).
    toLineNumber: usize,

    lastUntouchedLinePostEdit: usize,

    pub fn init(fromLineNumber: usize, toLineNumber: usize, lastUntouchedLinePostEdit: usize) ModelRawLinesDeleted {
        return ModelRawLinesDeleted{
            .lastUntouchedLinePostEdit = lastUntouchedLinePostEdit,
            .fromLineNumber = fromLineNumber,
            .toLineNumber = toLineNumber,
        };
    }
};

// An event describing that line(s) have been inserted in a model.
// @internal
pub const ModelRawLinesInserted = struct {
    // Before what line did the insertion begin
    fromLineNumber: usize,
    // `toLineNumber` - `fromLineNumber` + 1 denotes the number of lines that were inserted
    toLineNumber: usize,
    fromLineNumberPostEdit: usize,
    toLineNumberPostEdit: usize,
    count: usize,
    // The text that was inserted
    allocator: Allocator,
    detail: ArrayList(String),
    // The injected texts for every inserted line.
    injectedTexts: ArrayList(?[]const LineInjectedText),

    pub fn init(allocator: Allocator, fromLineNumber: usize, fromLineNumberPostEdit: usize, count: usize, detail: ArrayList(String), injectedTexts: ArrayList(?[]const LineInjectedText)) ModelRawLinesInserted {
        return ModelRawLinesInserted{
            .fromLineNumber = fromLineNumber,
            .toLineNumber = fromLineNumber + count - 1,
            .fromLineNumberPostEdit = fromLineNumberPostEdit,
            .toLineNumberPostEdit = fromLineNumberPostEdit + count - 1,
            .count = count,
            .detail = detail,
            .allocator = allocator,
            .injectedTexts = injectedTexts,
        };
    }

    pub fn deinit(self: *ModelRawLinesInserted) void {
        for (self.detail.items) |line| line.deinit();
        self.detail.deinit(self.allocator);
        for (self.injectedTexts.items) |maybe_injected| {
            if (maybe_injected) |injected| LineInjectedText.freeEventCopy(self.allocator, injected);
        }
        self.injectedTexts.deinit(self.allocator);
    }
};

// An event describing that a model has had its EOL changed.
// @internal
pub const ModelRawEOLChanged = struct {
    pub fn init() ModelRawEOLChanged {
        return ModelRawEOLChanged{};
    }
};

pub const ModelRawChange = union(RawContentChangedType) {
    flush: ModelRawFlush,
    lineChanged: ModelRawLineChanged,
    linesDeleted: ModelRawLinesDeleted,
    linesInserted: ModelRawLinesInserted,
    eolChanged: ModelRawEOLChanged,

    pub fn changeType(self: ModelRawChange) RawContentChangedType {
        return switch (self) {
            .flush => RawContentChangedType.flush,
            .lineChanged => RawContentChangedType.lineChanged,
            .linesDeleted => RawContentChangedType.linesDeleted,
            .linesInserted => RawContentChangedType.linesInserted,
            .eolChanged => RawContentChangedType.eolChanged,
        };
    }

    pub fn deinit(self: *ModelRawChange) void {
        switch (self.*) {
            .lineChanged => self.lineChanged.deinit(),
            .linesInserted => self.linesInserted.deinit(),
            else => {},
        }
    }
};

// An event describing a change in the text of a model.
pub const ModelRawContentChangedEvent = struct {
    changes: std.ArrayList(ModelRawChange),
    // The new version id the model has transitioned to.
    versionId: i64,
    // Flag that indicates that this event was generated while undoing.
    isUndoing: bool,
    // Flag that indicates that this event was generated while redoing.
    isRedoing: bool,

    resultingSelection: ?[]Selection,

    pub fn init(changes: std.ArrayList(ModelRawChange), versionId: i64, isUndoing: bool, isRedoing: bool) ModelRawContentChangedEvent {
        return ModelRawContentChangedEvent{
            .changes = changes,
            .versionId = versionId,
            .isUndoing = isUndoing,
            .isRedoing = isRedoing,
            .resultingSelection = null,
        };
    }

    pub fn containsEvent(self: *const ModelRawContentChangedEvent, changedType: RawContentChangedType) bool {
        for (self.changes.items) |change| {
            if (change.changeType() == changedType) {
                return true;
            }
        }
        return false;
    }

    pub fn merge(allocator: Allocator, a: ModelRawContentChangedEvent, b: ModelRawContentChangedEvent) !ModelRawContentChangedEvent {
        var changes = try std.ArrayList(ModelRawChange).initCapacity(allocator, a.changes.items.len + b.changes.items.len);
        changes.appendSliceAssumeCapacity(a.changes.items);
        changes.appendSliceAssumeCapacity(b.changes.items);

        const versionId = b.versionId;
        const isUndoing = (a.isUndoing or b.isUndoing);
        const isRedoing = (a.isRedoing or b.isRedoing);
        return ModelRawContentChangedEvent.init(changes, versionId, isUndoing, isRedoing);
    }
};

// An event describing a change in injected text.
// @internal
pub const ModelInjectedTextChangedEvent = struct {
    changes: []ModelRawLineChanged,

    pub fn init(changes: []ModelRawLineChanged) ModelInjectedTextChangedEvent {
        return ModelInjectedTextChangedEvent{
            .changes = changes,
        };
    }
};

// An event describing that a line height has changed in the model.
// @internal
pub const ModelLineHeightChanged = struct {
    // Editor owner ID
    ownerId: usize,
    // The decoration ID that has changed.
    decorationId: u64,
    // The line that has changed.
    lineNumber: usize,
    // The line height on the line.
    lineHeight: ?usize,

    pub fn init(ownerId: usize, decorationId: u64, lineNumber: usize, lineHeight: ?usize) ModelLineHeightChanged {
        return ModelLineHeightChanged{
            .ownerId = ownerId,
            .decorationId = decorationId,
            .lineNumber = lineNumber,
            .lineHeight = lineHeight,
        };
    }
};

// An event describing a change in fonts.
// @internal
pub const ModelFontChanged = struct {
    // Editor owner ID
    ownerId: usize,
    // The line that has changed.
    lineNumber: usize,

    pub fn init(ownerId: usize, lineNumber: usize) ModelFontChanged {
        return ModelFontChanged{
            .ownerId = ownerId,
            .lineNumber = lineNumber,
        };
    }
};

// An event describing a change in fonts.
// @internal
pub const ModelFontChangedEvent = struct {
    changes: []ModelFontChanged,

    pub fn init(changes: []ModelFontChanged) ModelFontChangedEvent {
        return ModelFontChangedEvent{
            .changes = changes,
        };
    }
};

// An event describing a change of a line height.
// @internal
pub const ModelLineHeightChangedEvent = struct {
    changes: []ModelLineHeightChanged,

    pub fn init(changes: []ModelLineHeightChanged) ModelLineHeightChangedEvent {
        return ModelLineHeightChangedEvent{
            .changes = changes,
        };
    }

    pub fn affects(self: *const ModelLineHeightChangedEvent, rangeOrPosition: Range) bool {
        if (Range.isIRange(rangeOrPosition)) {
            for (self.changes) |change| {
                if (change.lineNumber >= rangeOrPosition.startLineNumber and change.lineNumber <= rangeOrPosition.endLineNumber) {
                    return true;
                }
            }
            return false;
        } else {
            for (self.changes) |change| {
                if (change.lineNumber == rangeOrPosition.lineNumber) {
                    return true;
                }
            }
            return false;
        }
    }
};

pub const InternalModelContentChangeEvent = struct {
    rawContentChangedEvent: ModelRawContentChangedEvent,
    contentChangedEvent: ModelContentChangedEvent,

    pub fn init(rawContentChangedEvent: ModelRawContentChangedEvent, contentChangedEvent: ModelContentChangedEvent) InternalModelContentChangeEvent {
        return InternalModelContentChangeEvent{
            .rawContentChangedEvent = rawContentChangedEvent,
            .contentChangedEvent = contentChangedEvent,
        };
    }

    pub fn deinit(self: *InternalModelContentChangeEvent, allocator: Allocator) void {
        for (self.rawContentChangedEvent.changes.items) |*change| change.deinit();
        self.rawContentChangedEvent.changes.deinit(allocator);
        self.contentChangedEvent.deinit(allocator);
    }

    /// On success both lists and their payloads transfer to the merged event.
    /// On allocation failure both input events retain ownership.
    pub fn merge(self: InternalModelContentChangeEvent, other: InternalModelContentChangeEvent, allocator: Allocator) !InternalModelContentChangeEvent {
        var a = self;
        var b = other;
        var raw = try ModelRawContentChangedEvent.merge(allocator, a.rawContentChangedEvent, b.rawContentChangedEvent);
        errdefer raw.changes.deinit(allocator);
        var content_changes = try std.ArrayList(ModelContentChange).initCapacity(allocator, a.contentChangedEvent.changes.items.len + b.contentChangedEvent.changes.items.len);
        content_changes.appendSliceAssumeCapacity(a.contentChangedEvent.changes.items);
        content_changes.appendSliceAssumeCapacity(b.contentChangedEvent.changes.items);
        a.rawContentChangedEvent.changes.deinit(allocator);
        b.rawContentChangedEvent.changes.deinit(allocator);
        a.contentChangedEvent.changes.deinit(allocator);
        b.contentChangedEvent.changes.deinit(allocator);

        return InternalModelContentChangeEvent{
            .rawContentChangedEvent = raw,
            .contentChangedEvent = ModelContentChangedEvent{
                .changes = content_changes,
                .eol = b.contentChangedEvent.eol,
                .versionId = b.contentChangedEvent.versionId,
                .isUndoing = a.contentChangedEvent.isUndoing or b.contentChangedEvent.isUndoing,
                .isRedoing = a.contentChangedEvent.isRedoing or b.contentChangedEvent.isRedoing,
                .isFlush = a.contentChangedEvent.isFlush or b.contentChangedEvent.isFlush,
                // both must be true to not confuse listeners who skip such edits
                .isEolChange = a.contentChangedEvent.isEolChange and b.contentChangedEvent.isEolChange,
            },
        };
    }
};
