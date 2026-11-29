// Port of `src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsImpl.ts`.
//
// The AST-backed queries and the upstream fallback matching/search helpers are
// both ported. Terminal adaptation: bracket colorization and guides consume the
// same `BracketPairsTree`, whose initial and token-aware ASTs are maintained
// independently until background tokenization completes. The AST resolves language configurations
// through the resolved `LanguageConfigurationService`, as upstream does; the
// upstream fallback matcher is used only above the AST size limit.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const TextModel = @import("../textModel.zig").TextModel;
const range_module = @import("../../core/range.zig");
const Range = range_module.Range;
const Position = @import("../../core/position.zig").Position;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const tree = @import("./bracketPairsTree/bracketPairsTree.zig");
const ModelContentChangedEvent = @import("../../textModelEvents.zig").ModelContentChangedEvent;
const LanguageConfigurationServiceChangeEvent = @import("../../languages/languageConfigurationRegistry.zig").LanguageConfigurationServiceChangeEvent;
const LanguageConfigurationService = @import("../../languages/languageConfigurationRegistry.zig").LanguageConfigurationService;
const ModelTokensChangedEvent = @import("../../textModelEvents.zig").ModelTokensChangedEvent;
const ResolvedLanguageConfiguration = @import("../../languages/languageConfigurationRegistry.zig").ResolvedLanguageConfiguration;
const RichEditBrackets = @import("../../languages/supports/richEditBrackets.zig").RichEditBrackets;
const RichEditBracket = @import("../../languages/supports/richEditBrackets.zig").RichEditBracket;
const BracketsUtils = @import("../../languages/supports/richEditBrackets.zig").BracketsUtils;
const ignoreBracketsInToken = @import("../../languages/supports.zig").ignoreBracketsInToken;
const LineTokens = @import("../../tokens/lineTokens.zig").LineTokens;
const StandardTokenType = @import("../../encodedTokenAttributes.zig").StandardTokenType;
const time_compat = @import("../../../../base/common/timeCompat.zig");
const NULL_LANGUAGE_ID = @import("../../languages.zig").NULL_LANGUAGE_ID;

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

pub const BracketPairInfo = struct {
    range: Range,
    openingBracketRange: Range,
    closingBracketRange: ?Range,
    nestingLevel: usize,
    nestingLevelOfEqualBracketType: usize,
    openingBracket: []const u8,
    closingBracket: ?[]const u8,
    isColorized: bool,
    _startOffset: usize,
    _endOffset: usize,
};

/// Upstream `BracketPairWithMinIndentationInfo`. The port keeps the pair info
/// and the computed indentation side by side instead of subclassing.
pub const BracketPairWithMinIndentationInfo = struct {
    pair: BracketPairInfo,
    /// `tree.max_safe_integer` when the pair contains no non-whitespace text.
    minVisibleColumnIndentation: i64,
};

pub const BracketPairsTextModelPart = struct {
    const Self = @This();

    allocator: Allocator,
    textModel: *TextModel,
    languageConfigurationService: *LanguageConfigurationService,
    bracketPairsTree: ?tree.BracketPairsTree,
    bracketsRequested: bool,
    _onDidChange: Emitter(void),

    pub fn init(allocator: Allocator, textModel: *TextModel, languageConfigurationService: *LanguageConfigurationService) Self {
        return .{
            .allocator = allocator,
            .textModel = textModel,
            .languageConfigurationService = languageConfigurationService,
            .bracketPairsTree = null,
            .bracketsRequested = false,
            ._onDidChange = Emitter(void).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.bracketPairsTree) |*pairs| pairs.deinit();
        self._onDidChange.deinit();
    }

    fn resolvedConfig(self: *Self, language_id: []const u8) ?*const ResolvedLanguageConfiguration {
        return self.languageConfigurationService.resolved(language_id);
    }

    /// Upstream builds the bracket AST only below this size.
    fn canBuildAst(self: *Self) bool {
        const max_supported_document_length: usize = 50_000 * 100;
        return self.textModel.getValueLength(null, false) <= max_supported_document_length;
    }

    /// Matching uses upstream's fallback only for documents too large for the
    /// AST; colorization settings do not change matching semantics.
    pub fn useFallbackMatcher(self: *Self) bool {
        // Upstream chooses the AST branch solely by `canBuildAST`; the
        // colorization setting must not change matching semantics.
        return !self.canBuildAst();
    }

    pub fn onDidChange(self: *Self, callback: *const fn (void) void) !void {
        try self._onDidChange.eventVoid(callback);
    }

    pub fn onDidChangeWithContext(self: *Self, ctx: anytype, callback: fn (void, @TypeOf(ctx)) anyerror!void) !void {
        try self._onDidChange.event(ctx, callback);
    }

    /// Whether an AST has been built already.
    pub fn hasDocument(self: *const Self) bool {
        return self.bracketPairsTree != null;
    }

    pub fn handleDidChangeContent(self: *Self, change: ModelContentChangedEvent) void {
        if (self.bracketPairsTree) |*pairs| pairs.handleContentChanged(change) catch self.markDirty();
    }

    pub fn handleDidChangeOptions(self: *Self) void {
        self.resetBracketPairsTree();
    }

    pub fn handleDidChangeLanguage(self: *Self) void {
        self.resetBracketPairsTree();
    }

    /// Any changed language can affect this document (its own language or an
    /// embedded one), so the port conservatively resets the existing tree.
    pub fn handleLanguageConfigurationServiceChange(self: *Self, e: LanguageConfigurationServiceChangeEvent) void {
        _ = e;
        self.resetBracketPairsTree();
    }

    pub fn handleDidChangeBackgroundTokenizationState(self: *Self) void {
        if (self.bracketPairsTree) |*pairs| pairs.handleDidChangeBackgroundTokenizationState();
    }

    pub fn handleDidChangeTokens(self: *Self, event: ModelTokensChangedEvent) void {
        if (self.bracketPairsTree) |*pairs| pairs.handleDidChangeTokens(event) catch self.markDirty();
    }

    /// A tokenization reset or failed queue allocation invalidates the tree.
    /// Recreate it lazily at the next query; do not retain outdated roots.
    pub fn markDirty(self: *Self) void {
        if (self.bracketPairsTree) |*pairs| pairs.deinit();
        self.bracketPairsTree = null;
    }

    fn resetBracketPairsTree(self: *Self) void {
        self.markDirty();
        self.updateBracketPairsTree() catch {};
    }

    pub fn isDirty(self: *const Self) bool {
        return if (self.bracketPairsTree) |*pairs| pairs.isDirty() else true;
    }

    pub fn updateNow(self: *Self) !void {
        try self.ensureUpToDate();
    }

    fn forwardTreeChange(_: void, self: *Self) !void {
        try self._onDidChange.fire({});
    }

    fn updateBracketPairsTree(self: *Self) !void {
        if (self.bracketsRequested and self.canBuildAst()) {
            if (self.bracketPairsTree == null) {
                self.bracketPairsTree = try tree.BracketPairsTree.init(self.allocator, self.textModel, self.languageConfigurationService);
                errdefer self.markDirty();
                try self.bracketPairsTree.?.onDidChange.event(self, forwardTreeChange);
                self._onDidChange.fire({}) catch {};
            }
        } else if (self.bracketPairsTree != null) {
            self.markDirty();
            self._onDidChange.fire({}) catch {};
        }
    }

    fn ensureUpToDate(self: *Self) !void {
        self.bracketsRequested = true;
        try self.updateBracketPairsTree();
        if (self.bracketPairsTree) |*pairs| try pairs.flushQueue();
    }

    fn visibleDocument(self: *const Self) ?tree.ParsedDocument {
        return if (self.bracketPairsTree) |*pairs| pairs.visibleDocument() else null;
    }

    fn pairClosesColorized(pair: tree.PairData) bool {
        if (pair.closing) |closing| {
            return closing.data.bracket.colorized_bracket_ids.intersects(pair.opening.data.bracket.bracket_ids);
        }
        return true;
    }

    const SmallBracketCounts = struct {
        const inline_cap = 16;
        const Entry = struct { key: []const u8, value: usize };
        inline_entries: [inline_cap]Entry = undefined,
        inline_len: usize = 0,
        overflow: ?std.StringHashMap(usize) = null,
        allocator: Allocator,

        fn init(allocator: Allocator) SmallBracketCounts {
            return .{ .allocator = allocator };
        }

        fn deinit(self: *SmallBracketCounts) void {
            if (self.overflow) |*map| map.deinit();
        }

        fn get(self: *const SmallBracketCounts, key: []const u8) usize {
            for (self.inline_entries[0..self.inline_len]) |entry| {
                if ((entry.key.ptr == key.ptr and entry.key.len == key.len) or std.mem.eql(u8, entry.key, key)) {
                    return entry.value;
                }
            }
            if (self.overflow) |*map| return map.get(key) orelse 0;
            return 0;
        }

        fn put(self: *SmallBracketCounts, key: []const u8, value: usize) !void {
            for (self.inline_entries[0..self.inline_len]) |*entry| {
                if ((entry.key.ptr == key.ptr and entry.key.len == key.len) or std.mem.eql(u8, entry.key, key)) {
                    entry.value = value;
                    return;
                }
            }
            if (self.inline_len < inline_cap) {
                self.inline_entries[self.inline_len] = .{ .key = key, .value = value };
                self.inline_len += 1;
                return;
            }
            if (self.overflow == null) {
                self.overflow = std.StringHashMap(usize).init(self.allocator);
            }
            try self.overflow.?.put(key, value);
        }
    };

    /// Streaming visitor matching upstream `BracketPairsTree.getBracketPairsInRange`'s
    /// `CallbackIterable`: avoids materializing an intermediate `ArrayList`.
    pub fn visitBracketPairsInRange(
        self: *Self,
        range: Range,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), BracketPairInfo) anyerror!bool,
    ) !void {
        if (!self.canBuildAst()) return;
        try self.ensureUpToDate();
        const document = self.visibleDocument() orelse return;
        var counts = SmallBracketCounts.init(self.allocator);
        defer counts.deinit();
        _ = try self.collectBracketPairsVisitor(
            false,
            document.root,
            0,
            tree.positionToLength(range.getStartPosition()),
            tree.positionToLength(range.getEndPosition()),
            0,
            &counts,
            ctx,
            callback,
        );
    }

    pub fn getBracketPairsInRange(self: *Self, range: Range) !ArrayList(BracketPairInfo) {
        if (!self.canBuildAst()) return ArrayList(BracketPairInfo).init(self.allocator);
        try self.ensureUpToDate();
        const document = self.visibleDocument() orelse return ArrayList(BracketPairInfo).init(self.allocator);
        const line_span = range.endLineNumber - range.startLineNumber + 1;
        var result = if (line_span > 1)
            try ArrayList(BracketPairInfo).initCapacity(self.allocator, @min(line_span * 2, 128))
        else
            ArrayList(BracketPairInfo).init(self.allocator);
        errdefer result.deinit();
        var counts = SmallBracketCounts.init(self.allocator);
        defer counts.deinit();
        _ = try self.collectBracketPairsVisitor(
            false,
            document.root,
            0,
            tree.positionToLength(range.getStartPosition()),
            tree.positionToLength(range.getEndPosition()),
            0,
            &counts,
            &result,
            struct {
                fn push(out: *ArrayList(BracketPairInfo), item: BracketPairInfo) !bool {
                    try out.append(item);
                    return true;
                }
            }.push,
        );
        return result;
    }

    pub fn getBracketPairsInRangeWithMinIndentation(self: *Self, range: Range) !ArrayList(BracketPairWithMinIndentationInfo) {
        if (!self.canBuildAst()) return ArrayList(BracketPairWithMinIndentationInfo).init(self.allocator);
        try self.ensureUpToDate();

        const document = self.visibleDocument() orelse return ArrayList(BracketPairWithMinIndentationInfo).init(self.allocator);
        const line_span = range.endLineNumber - range.startLineNumber + 1;
        var result = if (line_span > 1)
            try ArrayList(BracketPairWithMinIndentationInfo).initCapacity(self.allocator, @min(line_span * 2, 128))
        else
            ArrayList(BracketPairWithMinIndentationInfo).init(self.allocator);
        errdefer result.deinit();
        var counts = SmallBracketCounts.init(self.allocator);
        defer counts.deinit();
        _ = try self.collectBracketPairsVisitor(
            true,
            document.root,
            0,
            tree.positionToLength(range.getStartPosition()),
            tree.positionToLength(range.getEndPosition()),
            0,
            &counts,
            &result,
            struct {
                fn push(out: *ArrayList(BracketPairWithMinIndentationInfo), item: BracketPairWithMinIndentationInfo) !bool {
                    try out.append(item);
                    return true;
                }
            }.push,
        );
        return result;
    }

    /// Upstream `collectBracketPairs`.
    fn collectBracketPairsVisitor(
        self: *Self,
        comptime with_min_indentation: bool,
        node: *tree.AstNode,
        node_offset: tree.Length,
        start_offset: tree.Length,
        end_offset: tree.Length,
        level: usize,
        counts: *SmallBracketCounts,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), if (with_min_indentation) BracketPairWithMinIndentationInfo else BracketPairInfo) anyerror!bool,
    ) !bool {
        if (level > 200) return true;

        switch (node.data) {
            .pair => |pair| {
                const info = pair.opening.data.bracket.info;
                const equal_level = counts.get(info.bracket_text);
                try counts.put(info.bracket_text, equal_level + 1);
                defer counts.put(info.bracket_text, equal_level) catch {};

                const opening_end = tree.lengthAdd(node_offset, pair.opening.length);
                const pair_end = tree.lengthAdd(node_offset, node.length);
                const pair_range = tree.lengthsToRange(node_offset, pair_end);
                const pair_info = BracketPairInfo{
                    .range = pair_range,
                    .openingBracketRange = tree.lengthsToRange(node_offset, opening_end),
                    .closingBracketRange = if (pair.closing != null)
                        tree.lengthsToRange(tree.lengthAdd(opening_end, if (pair.child) |child| child.length else 0), pair_end)
                    else
                        null,
                    .nestingLevel = level,
                    .nestingLevelOfEqualBracketType = equal_level,
                    .openingBracket = info.bracket_text,
                    .closingBracket = if (pair.closing) |closing| closing.data.bracket.info.bracket_text else null,
                    .isColorized = info.colorized,
                    ._startOffset = self.textModel.getOffsetAt(pair_range.startPosition()),
                    ._endOffset = self.textModel.getOffsetAt(pair_range.endPosition()),
                };

                if (with_min_indentation) {
                    if (!try callback(ctx, .{
                        .pair = pair_info,
                        .minVisibleColumnIndentation = try tree.computeMinIndentation(node, node_offset, self.textModel),
                    })) return false;
                } else {
                    if (!try callback(ctx, pair_info)) return false;
                }

                if (pair.child) |child| {
                    const child_end = tree.lengthAdd(opening_end, child.length);
                    if (tree.lengthLessThanEqual(opening_end, end_offset) and
                        tree.lengthLessThanEqual(start_offset, child_end))
                    {
                        if (!try self.collectBracketPairsVisitor(
                            with_min_indentation,
                            child,
                            opening_end,
                            start_offset,
                            end_offset,
                            level + 1,
                            counts,
                            ctx,
                            callback,
                        )) return false;
                    }
                }
            },
            .list => |*list| {
                var offset = node_offset;
                for (list.items()) |child| {
                    const child_offset = offset;
                    offset = tree.lengthAdd(offset, child.length);
                    if (tree.lengthLessThanEqual(child_offset, end_offset) and
                        tree.lengthLessThanEqual(start_offset, offset))
                    {
                        if (!try self.collectBracketPairsVisitor(
                            with_min_indentation,
                            child,
                            child_offset,
                            start_offset,
                            end_offset,
                            level,
                            counts,
                            ctx,
                            callback,
                        )) return false;
                    }
                }
            },
            .text, .bracket, .invalid_bracket => {},
        }
        return true;
    }

    /// Streaming visitor matching upstream `BracketPairsTree.getBracketsInRange`'s
    /// `CallbackIterable`: lets consumers like `ColorizedBracketPairsDecorationProvider`
    /// emit decorations directly without an intermediate `ArrayList(BracketInfo)`.
    pub fn visitBracketsInRange(
        self: *Self,
        range: Range,
        onlyColorized: bool,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), BracketInfo) anyerror!bool,
    ) !void {
        if (!self.canBuildAst()) return;
        try self.ensureUpToDate();
        const document = self.visibleDocument() orelse return;

        const start_offset = tree.positionToLength(range.getStartPosition());
        const end_offset = tree.positionToLength(range.getEndPosition());
        var level_per_bracket_type = SmallBracketCounts.init(self.allocator);
        defer level_per_bracket_type.deinit();
        _ = try self.collectBracketsVisitor(
            document.root,
            0,
            document.root.length,
            start_offset,
            end_offset,
            0,
            0,
            &level_per_bracket_type,
            onlyColorized,
            false,
            ctx,
            callback,
        );
    }

    pub fn getBracketsInRange(self: *Self, range: Range, onlyColorized: bool) !ArrayList(BracketInfo) {
        if (!self.canBuildAst()) return ArrayList(BracketInfo).init(self.allocator);
        try self.ensureUpToDate();
        const document = self.visibleDocument() orelse return ArrayList(BracketInfo).init(self.allocator);

        const start_offset = tree.positionToLength(range.getStartPosition());
        const end_offset = tree.positionToLength(range.getEndPosition());
        const line_span = range.endLineNumber - range.startLineNumber + 1;
        var result = if (line_span > 1)
            try ArrayList(BracketInfo).initCapacity(self.allocator, @min(line_span * 4, 256))
        else
            ArrayList(BracketInfo).init(self.allocator);
        errdefer result.deinit();
        var level_per_bracket_type = SmallBracketCounts.init(self.allocator);
        defer level_per_bracket_type.deinit();
        _ = try self.collectBracketsVisitor(
            document.root,
            0,
            document.root.length,
            start_offset,
            end_offset,
            0,
            0,
            &level_per_bracket_type,
            onlyColorized,
            false,
            &result,
            struct {
                fn push(out: *ArrayList(BracketInfo), item: BracketInfo) !bool {
                    try out.append(item);
                    return true;
                }
            }.push,
        );
        return result;
    }

    /// Upstream `collectBrackets`: colorized nesting levels are computed during
    /// the traversal, because a closing bracket can colorize only some of the
    /// openings it closes.
    fn collectBracketsVisitor(
        self: *Self,
        node_: *tree.AstNode,
        node_offset_start_: tree.Length,
        node_offset_end_: tree.Length,
        start_offset: tree.Length,
        end_offset: tree.Length,
        level_: isize,
        nesting_level_of_equal_bracket_type_: usize,
        level_per_bracket_type: *SmallBracketCounts,
        only_colorized_brackets: bool,
        parent_pair_is_incomplete_: bool,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), BracketInfo) anyerror!bool,
    ) !bool {
        var node = node_;
        var node_offset_start = node_offset_start_;
        var node_offset_end = node_offset_end_;
        var level = level_;
        var nesting_level_of_equal_bracket_type = nesting_level_of_equal_bracket_type_;
        var parent_pair_is_incomplete = parent_pair_is_incomplete_;

        if (level > 200) return true;

        outer: while (true) {
            switch (node.data) {
                .list => |*list| {
                    for (list.items()) |child| {
                        node_offset_end = tree.lengthAdd(node_offset_start, child.length);
                        if (tree.lengthLessThanEqual(node_offset_start, end_offset) and
                            tree.lengthLessThanEqual(start_offset, node_offset_end))
                        {
                            const child_ends_after_end = tree.lengthLessThanEqual(end_offset, node_offset_end);
                            if (child_ends_after_end) {
                                // No child after this one in the requested window.
                                node = child;
                                continue :outer;
                            }

                            if (!try self.collectBracketsVisitor(
                                child,
                                node_offset_start,
                                node_offset_end,
                                start_offset,
                                end_offset,
                                level,
                                0,
                                level_per_bracket_type,
                                only_colorized_brackets,
                                false,
                                ctx,
                                callback,
                            )) return false;
                        }
                        node_offset_start = node_offset_end;
                    }
                    return true;
                },
                .pair => |pair| {
                    const colorize = !only_colorized_brackets or
                        pair.closing == null or
                        pairClosesColorized(pair);
                    const opening_text = pair.opening.data.bracket.info.bracket_text;
                    const level_per_bracket = level_per_bracket_type.get(opening_text);
                    if (colorize) {
                        try level_per_bracket_type.put(opening_text, level_per_bracket + 1);
                    }
                    defer if (colorize) level_per_bracket_type.put(opening_text, level_per_bracket) catch {};

                    const child_count = node.childrenLength();
                    var child_index: usize = 0;
                    while (child_index < child_count) : (child_index += 1) {
                        const child = node.child(child_index) orelse continue;
                        node_offset_end = tree.lengthAdd(node_offset_start, child.length);
                        if (tree.lengthLessThanEqual(node_offset_start, end_offset) and
                            tree.lengthLessThanEqual(start_offset, node_offset_end))
                        {
                            const child_ends_after_end = tree.lengthLessThanEqual(end_offset, node_offset_end);
                            if (child_ends_after_end and child.kind != .bracket) {
                                // Don't descend for brackets: they can be
                                // unclosed/unopened and still need a visit.
                                node = child;
                                if (colorize) {
                                    level += 1;
                                    nesting_level_of_equal_bracket_type = level_per_bracket + 1;
                                } else {
                                    nesting_level_of_equal_bracket_type = level_per_bracket;
                                }
                                parent_pair_is_incomplete = pair.closing == null;
                                continue :outer;
                            }

                            if (colorize or child.kind != .bracket or pair.closing == null) {
                                if (!try self.collectBracketsVisitor(
                                    child,
                                    node_offset_start,
                                    node_offset_end,
                                    start_offset,
                                    end_offset,
                                    if (colorize) level + 1 else level,
                                    if (colorize) level_per_bracket + 1 else level_per_bracket,
                                    level_per_bracket_type,
                                    only_colorized_brackets,
                                    pair.closing == null,
                                    ctx,
                                    callback,
                                )) return false;
                            }
                        }
                        node_offset_start = node_offset_end;
                    }

                    return true;
                },
                .invalid_bracket => |invalid| {
                    const range = tree.lengthsToRange(node_offset_start, node_offset_end);
                    return try callback(ctx, .{
                        .range = range,
                        .nestingLevel = level - 1,
                        .nestingLevelOfEqualBracketType = 0,
                        .isInvalid = true,
                        .isColorized = false,
                        .bracketText = invalid.info.bracket_text,
                        .languageId = invalid.info.language_id,
                        ._startOffset = self.textModel.getOffsetAt(range.startPosition()),
                        ._endOffset = self.textModel.getOffsetAt(range.endPosition()),
                    });
                },
                .bracket => {
                    const info = node.data.bracket.info;
                    const range = tree.lengthsToRange(node_offset_start, node_offset_end);
                    return try callback(ctx, .{
                        .range = range,
                        .nestingLevel = level - 1,
                        .nestingLevelOfEqualBracketType = if (nesting_level_of_equal_bracket_type == 0) 0 else nesting_level_of_equal_bracket_type - 1,
                        .isInvalid = parent_pair_is_incomplete,
                        .isColorized = info.colorized,
                        .bracketText = info.bracket_text,
                        .languageId = info.language_id,
                        ._startOffset = self.textModel.getOffsetAt(range.startPosition()),
                        ._endOffset = self.textModel.getOffsetAt(range.endPosition()),
                    });
                },
                .text => return true,
            }
        }
    }

    pub fn hasUnmatchedClosingBracketAfter(self: *Self, position: Position, openingBracket: []const u8) bool {
        if (!self.canBuildAst()) return false;
        // The query is only meaningful once the AST can see every line.
        if (!tree.allLinesHaveAccurateTokens(self.textModel)) return false;
        self.ensureUpToDate() catch return false;
        const document = (self.bracketPairsTree orelse return false).astWithTokens;
        return self.hasUnmatchedAfter(document.root, 0, tree.positionToLength(position), openingBracket);
    }

    /// Query the bracket tree directly rather than rebuilding a second flat
    /// list of every bracket on each edit. The node's missing set identifies
    /// subtrees which cannot contain any unexpected closing bracket.
    fn hasUnmatchedAfter(self: *Self, node: *tree.AstNode, offset: tree.Length, position: tree.Length, opening: []const u8) bool {
        if (node.missing.isEmpty() or tree.lengthLessThanEqual(tree.lengthAdd(offset, node.length), position)) return false;
        switch (node.data) {
            .invalid_bracket => |invalid| return tree.lengthLessThanEqual(position, offset) and
                isClosingBracketOf(self.languageConfigurationService, invalid.info.language_id, opening, invalid.info.bracket_text),
            .pair => |pair| return if (pair.child) |child|
                self.hasUnmatchedAfter(child, tree.lengthAdd(offset, pair.opening.length), position, opening)
            else
                false,
            .list => |*list| {
                var child_offset = offset;
                for (list.items()) |child| {
                    if (self.hasUnmatchedAfter(child, child_offset, position, opening)) return true;
                    child_offset = tree.lengthAdd(child_offset, child.length);
                }
                return false;
            },
            .text, .bracket => return false,
        }
    }

    pub fn findMatchingBracketUp(self: *Self, bracket: []const u8, position: Position, maxDuration: ?i64) ?Range {
        if (!self.canBuildAst()) {
            return self.findMatchingBracketUpFallback(bracket, position, maxDuration);
        }
        const point = Range.init(position.lineNumber, position.column, position.lineNumber, position.column);
        const Ctx = struct {
            target: []const u8,
            result: ?Range = null,
            fn visit(ctx: *@This(), pair: BracketPairInfo) !bool {
                if (pair.closingBracket) |closing| {
                    if (std.mem.eql(u8, closing, ctx.target)) ctx.result = pair.openingBracketRange;
                }
                return true;
            }
        };
        var ctx = Ctx{ .target = bracket };
        self.visitBracketPairsInRange(point, &ctx, Ctx.visit) catch return null;
        return ctx.result;
    }

    pub fn findPrevBracket(self: *Self, position: Position) ?BracketInfo {
        if (self.useFallbackMatcher()) return self.findPrevBracketFallback(position);
        self.ensureUpToDate() catch return null;
        const document = self.visibleDocument() orelse return null;
        return self.getFirstBracketBefore(
            document.root,
            0,
            document.root.length,
            tree.positionToLength(position),
        );
    }

    pub fn findNextBracket(self: *Self, position: Position) ?BracketInfo {
        if (self.useFallbackMatcher()) return self.findNextBracketFallback(position);
        self.ensureUpToDate() catch return null;
        const document = self.visibleDocument() orelse return null;
        return self.getFirstBracketAfter(
            document.root,
            0,
            document.root.length,
            tree.positionToLength(position),
        );
    }

    fn bracketInfoAt(self: *Self, node_: *tree.AstNode, node_offset_start: tree.Length, node_offset_end: tree.Length) BracketInfo {
        const info = node_.data.bracket.info;
        const range = tree.lengthsToRange(node_offset_start, node_offset_end);
        return .{
            .range = range,
            .nestingLevel = 0,
            .nestingLevelOfEqualBracketType = 0,
            .isInvalid = false,
            .isColorized = info.colorized,
            .bracketText = info.bracket_text,
            .languageId = info.language_id,
            ._startOffset = self.textModel.getOffsetAt(range.startPosition()),
            ._endOffset = self.textModel.getOffsetAt(range.endPosition()),
        };
    }

    /// Upstream `getFirstBracketBefore`: unexpected closers are skipped.
    fn getFirstBracketBefore(
        self: *Self,
        node: *tree.AstNode,
        node_offset_start: tree.Length,
        node_offset_end: tree.Length,
        position: tree.Length,
    ) ?BracketInfo {
        switch (node.data) {
            .list, .pair => {
                var child_index = node.childrenLength();
                while (child_index > 0) {
                    child_index -= 1;
                    const child = node.child(child_index) orelse continue;
                    var child_offset = node_offset_start;
                    var earlier: usize = 0;
                    while (earlier < child_index) : (earlier += 1) {
                        if (node.child(earlier)) |previous| child_offset = tree.lengthAdd(child_offset, previous.length);
                    }
                    const child_offset_end = tree.lengthAdd(child_offset, child.length);
                    if (tree.lengthLessThan(child_offset, position)) {
                        if (self.getFirstBracketBefore(child, child_offset, child_offset_end, position)) |result| return result;
                    }
                }
                return null;
            },
            .invalid_bracket => return null,
            .bracket => return self.bracketInfoAt(node, node_offset_start, node_offset_end),
            .text => return null,
        }
    }

    /// Upstream `getFirstBracketAfter`.
    fn getFirstBracketAfter(
        self: *Self,
        node: *tree.AstNode,
        node_offset_start: tree.Length,
        node_offset_end: tree.Length,
        position: tree.Length,
    ) ?BracketInfo {
        switch (node.data) {
            .list, .pair => {
                var child_offset = node_offset_start;
                var child_index: usize = 0;
                while (child_index < node.childrenLength()) : (child_index += 1) {
                    const child = node.child(child_index) orelse continue;
                    const child_offset_end = tree.lengthAdd(child_offset, child.length);
                    if (tree.lengthLessThan(position, child_offset_end)) {
                        if (self.getFirstBracketAfter(child, child_offset, child_offset_end, position)) |result| return result;
                    }
                    child_offset = child_offset_end;
                }
                return null;
            },
            .invalid_bracket => return null,
            .bracket => return self.bracketInfoAt(node, node_offset_start, node_offset_end),
            .text => return null,
        }
    }

    pub fn findEnclosingBrackets(self: *Self, position: Position, maxDuration: ?i64) ?[2]Range {
        if (self.useFallbackMatcher()) return self.findEnclosingBracketsFallback(position, maxDuration);

        // Upstream takes the last pair in traversal order whose range strictly
        // contains the zero-length position range.
        const point = Range.init(position.lineNumber, position.column, position.lineNumber, position.column);
        const Ctx = struct {
            point: Range,
            best: ?[2]Range = null,
            fn visit(ctx: *@This(), pair: BracketPairInfo) !bool {
                const close_range = pair.closingBracketRange orelse return true;
                if (Range.strictContainsRange(&pair.range, &ctx.point)) {
                    ctx.best = .{ pair.openingBracketRange, close_range };
                }
                return true;
            }
        };
        var ctx = Ctx{ .point = point };
        self.visitBracketPairsInRange(point, &ctx, Ctx.visit) catch return null;
        return ctx.best;
    }

    pub fn matchBracket(self: *Self, position: Position, maxDuration: ?i64) ?[2]Range {
        if (self.useFallbackMatcher()) return self.matchBracketFallback(position, maxDuration);

        // Upstream picks the rightmost bracket range containing the position.
        // This matters when two adjacent bracket ranges share a boundary, e.g.
        // `(())` at the column between `)` and `)`: the closing bracket starts
        // where the inner one ends.
        const point = Range.init(position.lineNumber, position.column, position.lineNumber, position.column);
        const Ctx = struct {
            position: Position,
            best: ?[2]Range = null,
            best_range: ?Range = null,
            fn visit(ctx: *@This(), pair: BracketPairInfo) !bool {
                const close_range = pair.closingBracketRange orelse return true;
                const bracket_range = if (pair.openingBracketRange.containsPosition(&ctx.position))
                    pair.openingBracketRange
                else if (close_range.containsPosition(&ctx.position))
                    close_range
                else
                    return true;

                if (ctx.best_range == null or
                    range_module.compareRangesUsingStarts(&bracket_range, &ctx.best_range.?) > 0)
                {
                    ctx.best = .{ pair.openingBracketRange, close_range };
                    ctx.best_range = bracket_range;
                }
                return true;
            }
        };
        var ctx = Ctx{ .position = position };
        self.visitBracketPairsInRange(point, &ctx, Ctx.visit) catch return null;
        return ctx.best;
    }

    // #region Upstream fallback bracket matcher
    //
    // Port of the non-AST branch of `bracketPairsImpl.ts`. The terminal uses
    // it when bracket-pair colorization is disabled (no AST consumer) or the
    // document exceeds the AST size limit. Unlike the AST parser it tokenizes
    // only the lines it actually scans.

    const BracketRangeResult = union(enum) {
        range: Range,
        none,
        canceled,
    };

    const BracketMatchResult = union(enum) {
        pair: [2]Range,
        none,
        canceled,
    };

    const ContinueSearchPredicate = struct {
        io: std.Io,
        deadline_ms: i64,
        calls: usize = 0,

        fn init(io: std.Io, max_duration: ?i64) ContinueSearchPredicate {
            return .{ .io = io, .deadline_ms = if (max_duration) |d| time_compat.milliTimestamp(io) + d else 0 };
        }

        fn tick(self: *ContinueSearchPredicate) bool {
            self.calls += 1;
            if (self.calls % 100 != 0) return true;
            if (self.deadline_ms == 0) return true;
            return time_compat.milliTimestamp(self.io) < self.deadline_ms;
        }
    };

    fn ensureLineTokenized(self: *Self, line_number: usize) void {
        if (!self.textModel.hasAccurateTokensForLine(line_number)) {
            self.textModel.forceTokenization(line_number);
        }
    }

    /// The TextMate adapter in this port leaves token language ids at
    /// `nullLanguage`; the bracket AST parser falls back to the model
    /// language, so the fallback matcher does the same.
    fn tokenLanguage(self: *Self, line_tokens: *const LineTokens, index: usize) []const u8 {
        const language = line_tokens.getLanguageId(index);
        if (std.mem.eql(u8, language, NULL_LANGUAGE_ID)) return self.textModel.getLanguageId();
        return language;
    }

    fn lowerInto(buf: []u8, text: []const u8) ?[]const u8 {
        if (text.len > buf.len) return null;
        for (text, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
        return buf[0..text.len];
    }

    const SearchOffsets = struct {
        start: usize,
        end: usize,
    };

    fn establishBracketSearchOffsets(
        self: *Self,
        line_tokens: *const LineTokens,
        line_text: []const u8,
        position: Position,
        brackets: *const RichEditBrackets,
        token_index: usize,
    ) SearchOffsets {
        const token_count = line_tokens.getCount();
        const current_language = self.tokenLanguage(line_tokens, token_index);
        var start = position.column - 1;
        if (start > brackets.maxBracketLength) start -= brackets.maxBracketLength else start = 0;
        var i = token_index;
        while (i > 0) {
            i -= 1;
            const token_end = line_tokens.getEndOffset(i);
            if (token_end <= start) break;
            if (ignoreBracketsInToken(line_tokens.getStandardTokenType(i)) or
                !std.mem.eql(u8, self.tokenLanguage(line_tokens, i), current_language))
            {
                start = token_end;
                break;
            }
        }

        var end = @min(line_text.len, position.column - 1 + brackets.maxBracketLength);
        i = token_index + 1;
        while (i < token_count) : (i += 1) {
            const token_start = line_tokens.getStartOffset(i);
            if (token_start >= end) break;
            if (ignoreBracketsInToken(line_tokens.getStandardTokenType(i)) or
                !std.mem.eql(u8, self.tokenLanguage(line_tokens, i), current_language))
            {
                end = token_start;
                break;
            }
        }
        return .{ .start = start, .end = end };
    }

    fn matchBracketFallback(self: *Self, position: Position, max_duration: ?i64) ?[2]Range {
        var predicate = ContinueSearchPredicate.init(self.textModel.clockIo(), max_duration);
        return switch (self.matchBracketWithPredicate(position, &predicate)) {
            .pair => |pair| pair,
            else => null,
        };
    }

    fn matchBracketWithPredicate(
        self: *Self,
        position: Position,
        predicate: *ContinueSearchPredicate,
    ) BracketMatchResult {
        const line_number = position.lineNumber;
        self.ensureLineTokenized(line_number);
        var line_text = self.textModel.getLineContent(line_number) catch return .none;
        defer line_text.deinit();
        var line_tokens = self.textModel.tokenization().getLineTokens(line_number) catch return .none;
        defer line_tokens.deinit();
        const token_count = line_tokens.getCount();
        if (token_count == 0) return .none;
        const token_index = line_tokens.findTokenIndexAtOffset(position.column - 1);
        if (token_index >= token_count) return .none;

        const resolved = self.resolvedConfig(self.tokenLanguage(&line_tokens, token_index)) orelse return .none;
        const brackets = resolved.getBrackets() orelse return .none;
        if (!ignoreBracketsInToken(line_tokens.getStandardTokenType(token_index))) {
            const offsets = establishBracketSearchOffsets(self, &line_tokens, line_text.items, position, brackets, token_index);
            var search_start = offsets.start;
            var best: ?[2]Range = null;
            while (true) {
                const found = BracketsUtils.findNextBracketInRange(
                    &brackets.forwardRegex,
                    line_number,
                    line_text.items,
                    search_start,
                    offsets.end,
                ) orelse break;
                if (found.startColumn <= position.column and position.column <= found.endColumn) {
                    var lower_buf: [64]u8 = undefined;
                    const lowered = lowerInto(&lower_buf, line_text.items[found.startColumn - 1 .. found.endColumn - 1]) orelse break;
                    const bracket = brackets.textIsBracket.get(lowered) orelse break;
                    const is_open = brackets.textIsOpenBracket.get(lowered) orelse false;
                    switch (self.matchFoundBracket(found, bracket, is_open, predicate)) {
                        .pair => |pair| best = pair,
                        .canceled => return .canceled,
                        .none => {},
                    }
                }
                search_start = found.endColumn - 1;
            }
            if (best) |pair| return .{ .pair = pair };
        }

        // If the position is between two tokens, also try the previous token.
        if (token_index > 0 and line_tokens.getStartOffset(token_index) == position.column - 1) {
            const prev_index = token_index - 1;
            if (!ignoreBracketsInToken(line_tokens.getStandardTokenType(prev_index))) {
                const prev_resolved = self.resolvedConfig(self.tokenLanguage(&line_tokens, prev_index)) orelse return .none;
                const prev_brackets = prev_resolved.getBrackets() orelse return .none;
                const offsets = establishBracketSearchOffsets(self, &line_tokens, line_text.items, position, prev_brackets, prev_index);
                const found = (BracketsUtils.findPrevBracketInRange(
                    self.allocator,
                    &prev_brackets.reversedRegex,
                    line_number,
                    line_text.items,
                    offsets.start,
                    offsets.end,
                ) catch null) orelse return .none;
                if (found.startColumn <= position.column and position.column <= found.endColumn) {
                    var lower_buf: [64]u8 = undefined;
                    const lowered = lowerInto(&lower_buf, line_text.items[found.startColumn - 1 .. found.endColumn - 1]) orelse return .none;
                    const bracket = prev_brackets.textIsBracket.get(lowered) orelse return .none;
                    const is_open = prev_brackets.textIsOpenBracket.get(lowered) orelse false;
                    return self.matchFoundBracket(found, bracket, is_open, predicate);
                }
            }
        }
        return .none;
    }

    fn matchFoundBracket(
        self: *Self,
        found: Range,
        bracket: *const RichEditBracket,
        is_open: bool,
        predicate: *ContinueSearchPredicate,
    ) BracketMatchResult {
        const matched = if (is_open)
            self.findMatchingBracketDown(bracket, found.getEndPosition(), predicate)
        else
            self.findMatchingBracketUpGroup(bracket, found.getStartPosition(), predicate);
        // The port's AST path returns opening-first; keep the fallback pair
        // ordered the same way (upstream treats the pair as unordered).
        return switch (matched) {
            .range => |range| .{ .pair = if (is_open) .{ found, range } else .{ range, found } },
            .canceled => .canceled,
            .none => .none,
        };
    }

    fn findMatchingBracketUpGroup(
        self: *Self,
        bracket: *const RichEditBracket,
        position: Position,
        predicate: *ContinueSearchPredicate,
    ) BracketRangeResult {
        var count: isize = -1;
        var line_number = position.lineNumber;
        while (line_number >= 1) : (line_number -= 1) {
            self.ensureLineTokenized(line_number);
            var line_text = self.textModel.getLineContent(line_number) catch return .none;
            defer line_text.deinit();
            var line_tokens = self.textModel.tokenization().getLineTokens(line_number) catch return .none;
            defer line_tokens.deinit();
            const token_count = line_tokens.getCount();
            if (token_count == 0) continue;

            var token_index: usize = token_count - 1;
            var search_start = line_text.items.len;
            var search_end = line_text.items.len;
            if (line_number == position.lineNumber) {
                token_index = @min(line_tokens.findTokenIndexAtOffset(position.column - 1), token_count - 1);
                search_start = position.column - 1;
                search_end = position.column - 1;
            }

            var prev_search_in_token = true;
            while (true) {
                const search_in_token = std.mem.eql(u8, self.tokenLanguage(&line_tokens, token_index), bracket.languageId) and
                    !ignoreBracketsInToken(line_tokens.getStandardTokenType(token_index));
                if (search_in_token) {
                    if (prev_search_in_token) {
                        search_start = line_tokens.getStartOffset(token_index);
                    } else {
                        search_start = line_tokens.getStartOffset(token_index);
                        search_end = line_tokens.getEndOffset(token_index);
                    }
                } else if (prev_search_in_token and search_start != search_end) {
                    switch (self.searchPrevMatchingBracketInRange(
                        bracket,
                        line_number,
                        line_text.items,
                        search_start,
                        search_end,
                        &count,
                        predicate,
                    )) {
                        .range => |range| return .{ .range = range },
                        .canceled => return .canceled,
                        .none => {},
                    }
                }
                prev_search_in_token = search_in_token;
                if (token_index == 0) break;
                token_index -= 1;
            }

            if (prev_search_in_token and search_start != search_end) {
                switch (self.searchPrevMatchingBracketInRange(
                    bracket,
                    line_number,
                    line_text.items,
                    search_start,
                    search_end,
                    &count,
                    predicate,
                )) {
                    .range => |range| return .{ .range = range },
                    .canceled => return .canceled,
                    .none => {},
                }
            }
        }
        return .none;
    }

    fn searchPrevMatchingBracketInRange(
        self: *Self,
        bracket: *const RichEditBracket,
        line_number: usize,
        line_text: []const u8,
        start_offset: usize,
        end_offset: usize,
        count: *isize,
        predicate: *ContinueSearchPredicate,
    ) BracketRangeResult {
        var search_end = end_offset;
        while (true) {
            if (!predicate.tick()) return .canceled;
            const found = (BracketsUtils.findPrevBracketInRange(
                self.allocator,
                &bracket.reversedRegex,
                line_number,
                line_text,
                start_offset,
                search_end,
            ) catch return .none) orelse return .none;
            var lower_buf: [64]u8 = undefined;
            const lowered = lowerInto(&lower_buf, line_text[found.startColumn - 1 .. found.endColumn - 1]) orelse return .none;
            if (bracket.isOpen(lowered)) {
                count.* += 1;
            } else if (bracket.isClose(lowered)) {
                count.* -= 1;
            }
            if (count.* == 0) return .{ .range = found };
            search_end = found.startColumn - 1;
        }
    }

    fn findMatchingBracketDown(
        self: *Self,
        bracket: *const RichEditBracket,
        position: Position,
        predicate: *ContinueSearchPredicate,
    ) BracketRangeResult {
        var count: isize = 1;
        const line_count = self.textModel.getLineCount();
        var line_number = position.lineNumber;
        while (line_number <= line_count) : (line_number += 1) {
            self.ensureLineTokenized(line_number);
            var line_text = self.textModel.getLineContent(line_number) catch return .none;
            defer line_text.deinit();
            var line_tokens = self.textModel.tokenization().getLineTokens(line_number) catch return .none;
            defer line_tokens.deinit();
            const token_count = line_tokens.getCount();
            if (token_count == 0) continue;

            var token_index: usize = 0;
            var search_start: usize = 0;
            var search_end: usize = 0;
            if (line_number == position.lineNumber) {
                token_index = @min(line_tokens.findTokenIndexAtOffset(position.column - 1), token_count - 1);
                search_start = position.column - 1;
                search_end = position.column - 1;
            }

            var prev_search_in_token = true;
            while (token_index < token_count) : (token_index += 1) {
                const search_in_token = std.mem.eql(u8, self.tokenLanguage(&line_tokens, token_index), bracket.languageId) and
                    !ignoreBracketsInToken(line_tokens.getStandardTokenType(token_index));
                if (search_in_token) {
                    if (prev_search_in_token) {
                        search_end = line_tokens.getEndOffset(token_index);
                    } else {
                        search_start = line_tokens.getStartOffset(token_index);
                        search_end = line_tokens.getEndOffset(token_index);
                    }
                } else if (prev_search_in_token and search_start != search_end) {
                    switch (searchNextMatchingBracketInRange(
                        bracket,
                        line_number,
                        line_text.items,
                        search_start,
                        search_end,
                        &count,
                        predicate,
                    )) {
                        .range => |range| return .{ .range = range },
                        .canceled => return .canceled,
                        .none => {},
                    }
                }
                prev_search_in_token = search_in_token;
            }

            if (prev_search_in_token and search_start != search_end) {
                switch (searchNextMatchingBracketInRange(
                    bracket,
                    line_number,
                    line_text.items,
                    search_start,
                    search_end,
                    &count,
                    predicate,
                )) {
                    .range => |range| return .{ .range = range },
                    .canceled => return .canceled,
                    .none => {},
                }
            }
        }
        return .none;
    }

    fn searchNextMatchingBracketInRange(
        bracket: *const RichEditBracket,
        line_number: usize,
        line_text: []const u8,
        start_offset: usize,
        end_offset: usize,
        count: *isize,
        predicate: *ContinueSearchPredicate,
    ) BracketRangeResult {
        var search_start = start_offset;
        while (true) {
            if (!predicate.tick()) return .canceled;
            const found = BracketsUtils.findNextBracketInRange(
                &bracket.forwardRegex,
                line_number,
                line_text,
                search_start,
                end_offset,
            ) orelse return .none;
            var lower_buf: [64]u8 = undefined;
            const lowered = lowerInto(&lower_buf, line_text[found.startColumn - 1 .. found.endColumn - 1]) orelse return .none;
            if (bracket.isOpen(lowered)) {
                count.* += 1;
            } else if (bracket.isClose(lowered)) {
                count.* -= 1;
            }
            if (count.* == 0) return .{ .range = found };
            search_start = found.endColumn - 1;
        }
    }

    fn findMatchingBracketUpFallback(self: *Self, bracket: []const u8, position: Position, max_duration: ?i64) ?Range {
        const language_id = self.textModel.getLanguageIdAtPosition(position.lineNumber, position.column);
        const resolved = self.resolvedConfig(language_id) orelse return null;
        const closing = resolved.bracketsNew.getClosingBracketInfo(bracket) orelse return null;
        const rich = resolved.getBrackets() orelse return null;
        const data = rich.textIsBracket.get(closing.bracketText) orelse return null;
        var predicate = ContinueSearchPredicate.init(self.textModel.clockIo(), max_duration);
        return switch (self.findMatchingBracketUpGroup(data, position, &predicate)) {
            .range => |range| range,
            else => null,
        };
    }

    const CountsEntry = struct {
        language_id: []const u8,
        counts: []isize,
    };

    fn savedCounts(
        self: *Self,
        saved: *ArrayList(CountsEntry),
        language_id: []const u8,
        count: usize,
    ) ![]isize {
        for (saved.items) |entry| {
            if (std.mem.eql(u8, entry.language_id, language_id)) return entry.counts;
        }
        const counts = try self.allocator.alloc(isize, count);
        @memset(counts, 0);
        try saved.append(.{ .language_id = language_id, .counts = counts });
        return counts;
    }

    fn searchEnclosingInRange(
        self: *Self,
        brackets: *const RichEditBrackets,
        counts: []isize,
        line_number: usize,
        line_text: []const u8,
        start_offset: usize,
        end_offset: usize,
        predicate: *ContinueSearchPredicate,
    ) BracketMatchResult {
        var search_start = start_offset;
        while (true) {
            if (!predicate.tick()) return .canceled;
            const found = BracketsUtils.findNextBracketInRange(
                &brackets.forwardRegex,
                line_number,
                line_text,
                search_start,
                end_offset,
            ) orelse return .none;
            var lower_buf: [64]u8 = undefined;
            const lowered = lowerInto(&lower_buf, line_text[found.startColumn - 1 .. found.endColumn - 1]) orelse return .none;
            const bracket = brackets.textIsBracket.get(lowered) orelse {
                search_start = found.endColumn - 1;
                continue;
            };
            if (bracket.index >= counts.len) return .none;
            if (bracket.isOpen(lowered)) {
                counts[bracket.index] += 1;
            } else if (bracket.isClose(lowered)) {
                counts[bracket.index] -= 1;
            }
            if (counts[bracket.index] == -1) {
                return self.matchFoundBracket(found, bracket, false, predicate);
            }
            search_start = found.endColumn - 1;
        }
    }

    fn findEnclosingBracketsFallback(self: *Self, position: Position, max_duration: ?i64) ?[2]Range {
        var predicate = ContinueSearchPredicate.init(self.textModel.clockIo(), max_duration);
        const line_count = self.textModel.getLineCount();
        var saved = ArrayList(CountsEntry).init(self.allocator);
        defer {
            for (saved.items) |entry| self.allocator.free(entry.counts);
            saved.deinit();
        }

        var language_id: ?[]const u8 = null;
        var resolved: ?*const ResolvedLanguageConfiguration = null;
        var brackets: ?*const RichEditBrackets = null;
        var counts: []isize = &.{};

        var line_number = position.lineNumber;
        while (line_number <= line_count) : (line_number += 1) {
            self.ensureLineTokenized(line_number);
            var line_text = self.textModel.getLineContent(line_number) catch return null;
            defer line_text.deinit();
            var line_tokens = self.textModel.tokenization().getLineTokens(line_number) catch return null;
            defer line_tokens.deinit();
            const token_count = line_tokens.getCount();
            if (token_count == 0) continue;

            var token_index: usize = 0;
            var search_start: usize = 0;
            var search_end: usize = 0;
            if (line_number == position.lineNumber) {
                token_index = @min(line_tokens.findTokenIndexAtOffset(position.column - 1), token_count - 1);
                search_start = position.column - 1;
                search_end = position.column - 1;
            }

            var prev_search_in_token = true;
            while (token_index < token_count) : (token_index += 1) {
                const token_language = self.tokenLanguage(&line_tokens, token_index);
                if (language_id == null or !std.mem.eql(u8, language_id.?, token_language)) {
                    if (resolved != null and brackets != null and prev_search_in_token and search_start != search_end) {
                        switch (self.searchEnclosingInRange(
                            brackets.?,
                            counts,
                            line_number,
                            line_text.items,
                            search_start,
                            search_end,
                            &predicate,
                        )) {
                            .pair => |pair| return pair,
                            .canceled => return null,
                            .none => {},
                        }
                        prev_search_in_token = false;
                    }
                    language_id = token_language;
                    resolved = self.resolvedConfig(token_language);
                    brackets = if (resolved) |r| r.getBrackets() else null;
                    counts = if (brackets) |b| (self.savedCounts(&saved, token_language, b.brackets.len) catch return null) else &.{};
                }

                const search_in_token = brackets != null and
                    !ignoreBracketsInToken(line_tokens.getStandardTokenType(token_index));
                if (search_in_token) {
                    if (prev_search_in_token) {
                        search_end = line_tokens.getEndOffset(token_index);
                    } else {
                        search_start = line_tokens.getStartOffset(token_index);
                        search_end = line_tokens.getEndOffset(token_index);
                    }
                } else if (resolved != null and brackets != null and prev_search_in_token and search_start != search_end) {
                    switch (self.searchEnclosingInRange(
                        brackets.?,
                        counts,
                        line_number,
                        line_text.items,
                        search_start,
                        search_end,
                        &predicate,
                    )) {
                        .pair => |pair| return pair,
                        .canceled => return null,
                        .none => {},
                    }
                }
                prev_search_in_token = search_in_token;
            }

            if (resolved != null and brackets != null and prev_search_in_token and search_start != search_end) {
                switch (self.searchEnclosingInRange(
                    brackets.?,
                    counts,
                    line_number,
                    line_text.items,
                    search_start,
                    search_end,
                    &predicate,
                )) {
                    .pair => |pair| return pair,
                    .canceled => return null,
                    .none => {},
                }
            }
        }
        return null;
    }

    fn toFoundBracket(self: *Self, resolved: *const ResolvedLanguageConfiguration, found: Range) ?BracketInfo {
        var raw = self.textModel.getValueInRange(found, .TextDefined) catch return null;
        defer raw.deinit();
        var lower_buf: [64]u8 = undefined;
        const lowered = lowerInto(&lower_buf, raw.items) orelse return null;
        const kind = resolved.bracketsNew.getBracketInfo(lowered) orelse return null;
        const bracket_text = switch (kind) {
            .openingBracketKind => |opening| opening.bracketText,
            .closingBracketKind => |closing| closing.bracketText,
        };
        return .{
            .range = found,
            .nestingLevel = 0,
            .nestingLevelOfEqualBracketType = 0,
            .isInvalid = false,
            .isColorized = false,
            .bracketText = bracket_text,
            .languageId = kind.languageId(),
            ._startOffset = self.textModel.getOffsetAt(found.startPosition()),
            ._endOffset = self.textModel.getOffsetAt(found.endPosition()),
        };
    }

    fn findNextBracketFallback(self: *Self, position: Position) ?BracketInfo {
        var resolved: ?*const ResolvedLanguageConfiguration = null;
        var brackets: ?*const RichEditBrackets = null;
        var language_id: ?[]const u8 = null;
        const line_count = self.textModel.getLineCount();

        var line_number = position.lineNumber;
        while (line_number <= line_count) : (line_number += 1) {
            self.ensureLineTokenized(line_number);
            var line_text = self.textModel.getLineContent(line_number) catch return null;
            defer line_text.deinit();
            var line_tokens = self.textModel.tokenization().getLineTokens(line_number) catch return null;
            defer line_tokens.deinit();
            const token_count = line_tokens.getCount();
            if (token_count == 0) continue;

            var token_index: usize = 0;
            var search_start: usize = 0;
            var search_end: usize = 0;
            if (line_number == position.lineNumber) {
                token_index = @min(line_tokens.findTokenIndexAtOffset(position.column - 1), token_count - 1);
                search_start = position.column - 1;
                search_end = position.column - 1;
                const token_language = self.tokenLanguage(&line_tokens, token_index);
                if (language_id == null or !std.mem.eql(u8, language_id.?, token_language)) {
                    language_id = token_language;
                    resolved = self.resolvedConfig(token_language);
                    brackets = if (resolved) |r| r.getBrackets() else null;
                }
            }

            var prev_search_in_token = true;
            while (token_index < token_count) : (token_index += 1) {
                const token_language = self.tokenLanguage(&line_tokens, token_index);
                if (language_id == null or !std.mem.eql(u8, language_id.?, token_language)) {
                    if (resolved != null and brackets != null and prev_search_in_token and search_start != search_end) {
                        const found = BracketsUtils.findNextBracketInRange(
                            &brackets.?.forwardRegex,
                            line_number,
                            line_text.items,
                            search_start,
                            search_end,
                        ) orelse null;
                        if (found) |range| {
                            if (self.toFoundBracket(resolved.?, range)) |info| return info;
                        }
                        prev_search_in_token = false;
                    }
                    language_id = token_language;
                    resolved = self.resolvedConfig(token_language);
                    brackets = if (resolved) |r| r.getBrackets() else null;
                }

                const search_in_token = brackets != null and
                    !ignoreBracketsInToken(line_tokens.getStandardTokenType(token_index));
                if (search_in_token) {
                    if (prev_search_in_token) {
                        search_end = line_tokens.getEndOffset(token_index);
                    } else {
                        search_start = line_tokens.getStartOffset(token_index);
                        search_end = line_tokens.getEndOffset(token_index);
                    }
                } else if (resolved != null and brackets != null and prev_search_in_token and search_start != search_end) {
                    const found = BracketsUtils.findNextBracketInRange(
                        &brackets.?.forwardRegex,
                        line_number,
                        line_text.items,
                        search_start,
                        search_end,
                    ) orelse null;
                    if (found) |range| {
                        if (self.toFoundBracket(resolved.?, range)) |info| return info;
                    }
                }
                prev_search_in_token = search_in_token;
            }

            if (resolved != null and brackets != null and prev_search_in_token and search_start != search_end) {
                const found = BracketsUtils.findNextBracketInRange(
                    &brackets.?.forwardRegex,
                    line_number,
                    line_text.items,
                    search_start,
                    search_end,
                ) orelse null;
                if (found) |range| {
                    if (self.toFoundBracket(resolved.?, range)) |info| return info;
                }
            }
        }
        return null;
    }

    fn findPrevBracketFallback(self: *Self, position: Position) ?BracketInfo {
        var resolved: ?*const ResolvedLanguageConfiguration = null;
        var brackets: ?*const RichEditBrackets = null;
        var language_id: ?[]const u8 = null;

        var line_number = position.lineNumber;
        while (line_number >= 1) : (line_number -= 1) {
            self.ensureLineTokenized(line_number);
            var line_text = self.textModel.getLineContent(line_number) catch return null;
            defer line_text.deinit();
            var line_tokens = self.textModel.tokenization().getLineTokens(line_number) catch return null;
            defer line_tokens.deinit();
            const token_count = line_tokens.getCount();
            if (token_count == 0) continue;

            var token_index: usize = token_count - 1;
            var search_start = line_text.items.len;
            var search_end = line_text.items.len;
            if (line_number == position.lineNumber) {
                token_index = @min(line_tokens.findTokenIndexAtOffset(position.column - 1), token_count - 1);
                search_start = position.column - 1;
                search_end = position.column - 1;
                const token_language = self.tokenLanguage(&line_tokens, token_index);
                if (language_id == null or !std.mem.eql(u8, language_id.?, token_language)) {
                    language_id = token_language;
                    resolved = self.resolvedConfig(token_language);
                    brackets = if (resolved) |r| r.getBrackets() else null;
                }
            }

            var prev_search_in_token = true;
            while (true) {
                const token_language = self.tokenLanguage(&line_tokens, token_index);
                if (language_id == null or !std.mem.eql(u8, language_id.?, token_language)) {
                    if (resolved != null and brackets != null and prev_search_in_token and search_start != search_end) {
                        const found = (BracketsUtils.findPrevBracketInRange(
                            self.allocator,
                            &brackets.?.reversedRegex,
                            line_number,
                            line_text.items,
                            search_start,
                            search_end,
                        ) catch null) orelse null;
                        if (found) |range| {
                            if (self.toFoundBracket(resolved.?, range)) |info| return info;
                        }
                        prev_search_in_token = false;
                    }
                    language_id = token_language;
                    resolved = self.resolvedConfig(token_language);
                    brackets = if (resolved) |r| r.getBrackets() else null;
                }

                const search_in_token = brackets != null and
                    !ignoreBracketsInToken(line_tokens.getStandardTokenType(token_index));
                if (search_in_token) {
                    if (prev_search_in_token) {
                        search_start = line_tokens.getStartOffset(token_index);
                    } else {
                        search_start = line_tokens.getStartOffset(token_index);
                        search_end = line_tokens.getEndOffset(token_index);
                    }
                } else if (resolved != null and brackets != null and prev_search_in_token and search_start != search_end) {
                    const found = (BracketsUtils.findPrevBracketInRange(
                        self.allocator,
                        &brackets.?.reversedRegex,
                        line_number,
                        line_text.items,
                        search_start,
                        search_end,
                    ) catch null) orelse null;
                    if (found) |range| {
                        if (self.toFoundBracket(resolved.?, range)) |info| return info;
                    }
                }
                prev_search_in_token = search_in_token;
                if (token_index == 0) break;
                token_index -= 1;
            }

            if (resolved != null and brackets != null and prev_search_in_token and search_start != search_end) {
                const found = (BracketsUtils.findPrevBracketInRange(
                    self.allocator,
                    &brackets.?.reversedRegex,
                    line_number,
                    line_text.items,
                    search_start,
                    search_end,
                ) catch null) orelse null;
                if (found) |range| {
                    if (self.toFoundBracket(resolved.?, range)) |info| return info;
                }
            }
        }
        return null;
    }

    // #endregion
};

fn isClosingBracketOf(service: *LanguageConfigurationService, languageId: []const u8, openingBracket: []const u8, closingText: []const u8) bool {
    const resolved = service.resolved(languageId) orelse return false;
    const config = resolved.underlyingConfig;
    // Upstream resolves `brackets` and `colorizedBracketPairs` into one
    // bracket table; a pair can be configured only as colorized.
    if (config.brackets) |brackets| {
        for (brackets) |pair| {
            if (std.mem.eql(u8, pair[0], openingBracket) and std.mem.eql(u8, pair[1], closingText)) return true;
        }
    }
    if (config.colorizedBracketPairs) |pairs| {
        for (pairs) |pair| {
            if (std.mem.eql(u8, pair[0], openingBracket) and std.mem.eql(u8, pair[1], closingText)) return true;
        }
    }
    return false;
}
