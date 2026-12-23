// Minecode adaptation of Helix commands.rs, helix-core/{object,movement}.rs.
// Only provider ranges are structural. Use VS Code's OutlineRequest and
// getSemanticTokens requests, and ask selection providers directly because
// smartSelect.ts always adds word ranges. No parser or text-based inference.
const std = @import("std");
const Allocator = std.mem.Allocator;
const languages = @import("../../../common/languages.zig");
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const selection = @import("../../../common/core/selection.zig");
const Selection = selection.Selection;
const host = @import("../../modal/common/modalHost.zig");
const outline = @import("../../documentSymbols/browser/outlineModel.zig");
const tokens = @import("../../semanticTokens/common/getSemanticTokens.zig");
const hx = @import("helixSelection.zig");
const utf16 = @import("../../../../base/common/utf16Position.zig");
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;

pub const Kind = enum {
    function,
    class,
    entry,
    @"test",
    parameter,
    comment,

    pub fn fromKey(key: u21) ?Kind {
        return switch (key) {
            'f' => .function,
            't' => .class,
            'e' => .entry,
            'T' => .@"test",
            'a' => .parameter,
            'c' => .comment,
            else => null,
        };
    }

    fn matches(self: Kind, symbol: languages.DocumentSymbol) bool {
        // VS Code SymbolKind (zero-based). There's no standard Test kind.
        return switch (self) {
            .function => switch (symbol.kind) {
                5, 8, 11 => true,
                else => false,
            },
            .class => switch (symbol.kind) {
                4, 9, 10, 22 => true,
                else => false,
            },
            .entry => switch (symbol.kind) {
                6, 7, 19, 21 => true,
                else => false,
            },
            .@"test" => std.mem.eql(u8, symbol.detail, "test"),
            .parameter, .comment => false,
        };
    }
};

pub const Action = enum { references, expand, shrink, start, end, next_sibling, prev_sibling, children, siblings, next, prev, around, inside };
pub const Intent = struct {
    action: Action,
    kind: ?Kind = null,
    extend: bool = false,
    count: usize = 1,

    pub fn unavailable(self: Intent) []const u8 {
        if (self.kind) |kind| switch (kind) {
            .parameter, .comment => return "Helix: semantic tokens unavailable",
            else => if (self.action == .inside) return "Helix: inner symbol range unavailable",
        };
        return switch (self.action) {
            .references => "Helix: document highlights unavailable",
            .expand, .shrink, .start, .end => "Helix: selection ranges unavailable",
            else => "Helix: document symbols unavailable",
        };
    }
};

pub const Request = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    editor: host.ITextEditor,
    version: u32,
    intent: Intent,
    original: []const Selection,
    context: *anyopaque,
    complete: *const fn (*anyopaque, *Request, ?[]Selection) void,
    invalidation: host.RequestInvalidation = undefined,
    subscriptions: ?host.Invalidations = null,
    symbols: ?*outline.OutlineRequest = null,
    ranges: ?IDisposable = null,
    full: ?*tokens.FullRequest = null,
    partial: ?*tokens.RangeRequest = null,
    starting: bool = true,
    done: bool = false,
    result: ?[]Selection = null,

    pub fn create(a: Allocator, editor: host.ITextEditor, original: []const Selection, intent: Intent, context: *anyopaque, complete: *const fn (*anyopaque, *Request, ?[]Selection) void) !*Request {
        const self = try a.create(Request);
        self.* = .{ .allocator = a, .arena = .init(a), .editor = editor, .version = editor.model.getVersionId(), .intent = intent, .original = undefined, .context = context, .complete = complete };
        errdefer self.deinit();
        self.original = try self.arena.allocator().dupe(Selection, original);
        return self;
    }

    pub fn deinit(self: *Request) void {
        self.detach();
        if (self.symbols) |req| req.cancel();
        if (self.ranges) |req| req.dispose();
        if (self.full) |req| req.deinit();
        if (self.partial) |req| req.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn detach(self: *Request) void {
        if (self.subscriptions) |subs| for (subs) |sub| sub.dispose();
        self.subscriptions = null;
    }

    fn invalidate(context: *anyopaque) void {
        const self: *Request = @ptrCast(@alignCast(context));
        self.finish(null);
    }

    fn finish(self: *Request, result: ?[]Selection) void {
        self.detach();
        self.done = true;
        self.result = result;
        if (!self.starting) self.complete(self.context, self, result);
    }

    // A cached/synchronous reply can arrive inside start. Don't release the
    // request until the provider has returned its cancellation handle.
    pub fn start(self: *Request) void {
        self.begin() catch self.finish(&.{});
        self.starting = false;
        if (self.done) self.complete(self.context, self, self.result);
    }

    fn begin(self: *Request) !void {
        const features = self.editor.language_features orelse return error.Unavailable;
        const a = self.arena.allocator();
        const model = self.editor.model;
        const watch = self.editor.watch_language_request_fn orelse return error.Unavailable;
        self.invalidation = .{ .context = self, .cancel = invalidate };
        self.subscriptions = try watch(self.editor.context, &self.invalidation);
        switch (self.intent.action) {
            .references => {
                const providers = try features.document_highlight_provider.ordered(a, model, false);
                const cursor = try hx.cursorPosition(model, self.original[0]);
                for (providers) |p| {
                    if (p.textual_fallback) continue;
                    if (p.request_document_highlights) |request| {
                        const pending = try request(p.context, a, model.interface(), cursor, .None, .{ .context = self, .complete = highlightsReady });
                        if (!self.done) self.ranges = pending orelse return error.Unavailable;
                    } else {
                        highlightsReady(self, p.provide_document_highlights(p.context, a, model.interface(), cursor, .None));
                    }
                    return;
                }
                return error.Unavailable;
            },
            .expand, .shrink, .start, .end => {
                const providers = try features.selection_range_provider.ordered(a, model, false);
                if (providers.len == 0) return error.Unavailable;
                const p = providers[0];
                const positions = try a.alloc(Position, self.original.len);
                for (self.original, positions) |sel, *pos| pos.* = try hx.cursorPosition(model, sel);
                if (p.request_selection_ranges) |request| {
                    const pending = try request(p.context, a, model.interface(), positions, .{ .context = self, .complete = rangesReady });
                    if (!self.done) self.ranges = pending;
                } else {
                    rangesReady(self, p.provide_selection_ranges(p.context, a, model.interface(), positions, .None));
                }
            },
            else => {
                if (self.intent.kind == .parameter or self.intent.kind == .comment) {
                    if (features.document_semantic_tokens_provider.has(model)) {
                        self.full = try tokens.FullRequest.create(self.allocator, &features.document_semantic_tokens_provider, model, .{ .context = self, .complete = fullReady });
                        self.full.?.start(model, null, null);
                    } else if (features.document_range_semantic_tokens_provider.has(model)) {
                        self.partial = try tokens.RangeRequest.create(self.allocator, &features.document_range_semantic_tokens_provider, model, .{ .context = self, .complete = partialReady });
                        self.partial.?.start(model, model.getFullModelRange());
                    } else return error.Unavailable;
                } else {
                    if (self.intent.action == .inside) return error.Unavailable;
                    const providers = try features.document_symbol_provider.ordered(a, model, false);
                    if (providers.len == 0) return error.Unavailable;
                    self.symbols = try outline.OutlineRequest.start(self.allocator, model, providers, self, symbolsReady);
                }
            },
        }
    }

    fn highlightsReady(ctx: *anyopaque, reply: anyerror!?[]const languages.DocumentHighlight) void {
        const self: *Request = @ptrCast(@alignCast(ctx));
        self.ranges = null;
        const items = (reply catch null) orelse return self.finish(&.{});
        const out = self.arena.allocator().alloc(Selection, items.len) catch return self.finish(&.{});
        const cursor = hx.cursorPosition(self.editor.model, self.original[0]) catch return self.finish(&.{});
        var len: usize = 0;
        var primary: usize = 0;
        for (items) |item| {
            if (!self.valid(item.range)) continue;
            if (item.range.containsPosition(&cursor) and cursor.isBefore(item.range.endPosition())) primary = len;
            out[len] = selection.fromRange(item.range, .LTR);
            len += 1;
        }
        if (primary != 0) std.mem.swap(Selection, &out[0], &out[primary]);
        self.finish(out[0..len]);
    }

    fn rangesReady(ctx: *anyopaque, reply: anyerror![]const []const languages.SelectionRange) void {
        const self: *Request = @ptrCast(@alignCast(ctx));
        self.ranges = null;
        self.finish(self.mapRanges(reply catch &.{}) catch &.{});
    }

    fn symbolsReady(ctx: *anyopaque, tree: *outline.OutlineModel) void {
        const self: *Request = @ptrCast(@alignCast(ctx));
        self.symbols = null;
        defer tree.deinit();
        self.finish(self.mapSymbols(tree) catch &.{});
    }

    fn fullReady(ctx: *anyopaque, req: *tokens.FullRequest) void {
        const self: *Request = @ptrCast(@alignCast(ctx));
        const selected = (req.takeSelected() catch null) orelse return self.finish(&.{});
        const result: []Selection = self.mapTokens(selected.provider.legend, selected.result) catch &.{};
        selected.provider.release_document_semantic_tokens(selected.provider.context, selected.result.id);
        self.finish(result);
    }

    fn partialReady(ctx: *anyopaque, req: *tokens.RangeRequest) void {
        const self: *Request = @ptrCast(@alignCast(ctx));
        const selected = req.selected() orelse return self.finish(&.{});
        self.finish(self.mapTokens(selected.provider.legend, selected.result) catch &.{});
    }

    fn valid(self: *Request, r: Range) bool {
        return !r.isEmpty() and Range.equalsRange(r, self.editor.model.validateRange(r));
    }

    fn mapRanges(self: *Request, buckets: []const []const languages.SelectionRange) ![]Selection {
        if (buckets.len != self.original.len) return &.{};
        const model = self.editor.model;
        const out = try self.arena.allocator().dupe(Selection, self.original);
        for (out, buckets) |*sel, bucket| {
            const cursor = try hx.cursorPosition(model, sel.*);
            const current = rangeOf(sel.*);
            var best: ?Range = null;
            for (bucket) |item| {
                const r = item.range;
                if (!self.valid(r) or !r.containsPosition(&cursor)) continue;
                if (self.intent.action == .shrink) {
                    if (current.containsRange(&r) and !Range.equalsRange(current, r) and (best == null or r.containsRange(&best.?))) best = r;
                    continue;
                }
                if (!r.containsRange(&current)) continue;
                if (self.intent.action == .expand and Range.equalsRange(current, r)) continue;
                if (self.intent.action == .start and r.startPosition().equals(cursor)) continue;
                if (self.intent.action == .end and r.endPosition().equals(cursor)) continue;
                if (best == null or best.?.containsRange(&r)) best = r;
            }
            const r = best orelse continue;
            if (self.intent.action == .expand or self.intent.action == .shrink) {
                sel.* = selection.fromRange(r, sel.getDirection());
            } else {
                const target = if (self.intent.action == .start) r.startPosition() else r.endPosition();
                const anchor = sel.getSelectionStart();
                if (self.intent.extend) {
                    sel.* = Selection.fromPositions(anchor, if (Position.compare(target, anchor) >= 0) try hx.nextGraphemePosition(model, target) else target);
                } else {
                    sel.* = selection.fromRange(Range.fromPositions(target, try hx.nextGraphemePosition(model, target)), sel.getDirection());
                }
            }
        }
        return out;
    }

    const Element = outline.OutlineElement;
    fn collect(self: *Request, elements: []*Element, objects: *std.ArrayList(Range)) Allocator.Error!void {
        for (elements) |elem| {
            if (self.intent.kind.?.matches(elem.symbol) and self.valid(elem.symbol.range)) try objects.append(self.arena.allocator(), elem.symbol.range);
            try self.collect(elem.children, objects);
        }
    }

    fn mapSymbols(self: *Request, tree: *outline.OutlineModel) ![]Selection {
        const a = self.arena.allocator();
        if (self.intent.kind != null) {
            var objects: std.ArrayList(Range) = .empty;
            try self.collect(tree.roots, &objects);
            return self.mapObjects(objects.items);
        }
        var out: std.ArrayList(Selection) = .empty;
        for (self.original) |sel| {
            const before = out.items.len;
            const current = rangeOf(sel);
            // Never treat independent providers as siblings.
            for (tree.groups) |group| {
                var elem = enclosing(group.children, current) orelse continue;
                const op = self.intent.action;
                if (op == .children) {
                    try self.appendElements(&out, elem.children, sel);
                } else {
                    while (true) {
                        const peers = if (elem.parent) |parent| parent.children else group.children;
                        if (op == .siblings) {
                            if (peers.len > 1) {
                                try self.appendElements(&out, peers, sel);
                                break;
                            }
                        } else {
                            const forward = op == .next_sibling;
                            const index = std.mem.indexOfScalar(*Element, peers, elem) orelse break;
                            if (if (forward) index + 1 < peers.len else index > 0) {
                                const r = peers[if (forward) index + 1 else index - 1].symbol.range;
                                if (self.valid(r)) try out.append(a, selection.fromRange(r, if (forward) .LTR else .RTL));
                                break;
                            }
                        }
                        elem = elem.parent orelse break;
                    }
                }
                break;
            }
            if (out.items.len == before) try out.append(a, sel);
        }
        return out.items;
    }

    fn appendElements(self: *Request, out: *std.ArrayList(Selection), elements: []*Element, sel: Selection) !void {
        for (elements) |elem| {
            if (self.valid(elem.symbol.range)) try out.append(self.arena.allocator(), selection.fromRange(elem.symbol.range, sel.getDirection()));
        }
    }

    fn enclosing(elements: []*Element, current: Range) ?*Element {
        for (elements) |elem| {
            if (elem.symbol.range.containsRange(&current)) return enclosing(elem.children, current) orelse elem;
        }
        return null;
    }

    fn mapTokens(self: *Request, legend: languages.SemanticTokensLegend, result: languages.SemanticTokensResult) ![]Selection {
        const data = switch (result.payload) {
            .full => |data| data,
            .delta => return &.{},
        };
        if (data.len % 5 != 0) return &.{};
        const name = @tagName(self.intent.kind.?);
        const model = self.editor.model;
        const a = self.arena.allocator();
        var objects: std.ArrayList(Range) = .empty;
        var line: usize = 1;
        var offset: usize = 0;
        var indexed: usize = 0;
        var index: ?utf16.LineIndex = null;
        defer if (index) |*idx| idx.deinit(self.allocator);
        var i: usize = 0;
        while (i < data.len) : (i += 5) {
            line +|= data[i];
            if (line > model.getLineCount()) break;
            if (data[i] != 0) offset = 0;
            offset +|= data[i + 1];
            const length = data[i + 2];
            const kind = data[i + 3];
            if (kind >= legend.token_types.len or !std.mem.eql(u8, legend.token_types[kind], name)) continue;
            if (indexed != line) {
                var text = try model.getLineContent(line);
                defer text.deinit();
                const next = try utf16.LineIndex.init(self.allocator, text.items);
                if (index) |*idx| idx.deinit(self.allocator);
                index = next;
                indexed = line;
            }
            const r = Range.init(line, index.?.column(offset), line, index.?.column(offset +| length));
            if (self.valid(r)) try objects.append(a, r);
        }
        return self.mapObjects(objects.items);
    }

    fn mapObjects(self: *Request, objects: []const Range) ![]Selection {
        const op = self.intent.action;
        const out = try self.arena.allocator().dupe(Selection, self.original);
        for (out) |*sel| {
            const original = sel.*;
            var cursor = try hx.cursorPosition(self.editor.model, original);
            var found: ?Range = null;
            for (0..self.intent.count) |_| {
                var best: ?Range = null;
                for (objects) |r| {
                    const start_pos = r.startPosition();
                    const end_pos = r.endPosition();
                    switch (op) {
                        .next => if (start_pos.isBeforeOrEqual(cursor)) continue,
                        .prev => if (!end_pos.isBefore(cursor)) continue,
                        else => {
                            if (!r.containsPosition(&cursor) or end_pos.equals(cursor)) continue;
                            if (found) |prior| if (!r.containsRange(&prior) or Range.equalsRange(prior, r)) continue;
                        },
                    }
                    if (best) |prior| {
                        const first = Position.compare(start_pos, prior.startPosition());
                        const last = Position.compare(end_pos, prior.endPosition());
                        switch (op) {
                            .next => if (first > 0 or (first == 0 and last <= 0)) continue,
                            .prev => if (last < 0 or (last == 0 and first >= 0)) continue,
                            else => if (!prior.containsRange(&r)) continue,
                        }
                    }
                    best = r;
                }
                const r = best orelse break;
                found = r;
                if (op == .next) cursor = try hx.prevGraphemePosition(self.editor.model, r.endPosition());
                if (op == .prev) cursor = r.startPosition();
            }
            const r = found orelse continue;
            if (op == .around or op == .inside) {
                sel.* = selection.fromRange(r, original.getDirection());
            } else if (self.intent.extend) {
                const anchor = original.getSelectionStart();
                sel.* = Selection.fromPositions(anchor, if (r.endPosition().isBefore(anchor)) r.startPosition() else r.endPosition());
            } else {
                sel.* = selection.fromRange(r, if (op == .next) .LTR else .RTL);
            }
        }
        return out;
    }
};

fn rangeOf(sel: Selection) Range {
    return Range.fromPositions(sel.getStartPosition(), sel.getEndPosition());
}
