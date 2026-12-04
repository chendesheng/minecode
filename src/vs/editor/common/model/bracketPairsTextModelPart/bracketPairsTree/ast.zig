// Port of `src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/ast.ts`.
//
// Node lengths are UTF-8 byte lengths. Native ownership adaptation:
// cached subtrees are reference-counted, `AstNode` slots are recycled through
// a typed `MemoryPool(AstNode)` owned by `NodeRegion`, and `(2,3)` list nodes
// store up to 3 children inline without a secondary slice allocation. The 2-3
// tree's mutable path is copied only when shared, analogous to upstream's
// immutable list nodes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const TextModel = @import("../../textModel.zig").TextModel;
const CursorColumns = @import("../../../core/cursorColumns.zig").CursorColumns;
const length_mod = @import("./length.zig");
const Length = length_mod.Length;
const lengthAdd = length_mod.lengthAdd;
const lengthLineCount = length_mod.lengthLineCount;
const lengthColumnCount = length_mod.lengthColumnCount;
const set_mod = @import("./smallImmutableSet.zig");
const SmallImmutableSet = set_mod.SmallImmutableSet;
const tokenizer_mod = @import("./tokenizer.zig");
const Token = tokenizer_mod.Token;
const BracketInfo = tokenizer_mod.BracketInfo;

pub const NodeKind = enum { text, bracket, pair, invalid_bracket, list };

pub const Data = union(enum) {
    text: void,
    bracket: *const BracketData,
    pair: PairData,
    invalid_bracket: *const InvalidData,
    list: ListData,
};

pub const BracketData = struct {
    info: BracketInfo,
    bracket_ids: SmallImmutableSet,
    colorized_bracket_ids: SmallImmutableSet = .{},
};

pub const PairData = struct {
    opening: *AstNode,
    child: ?*AstNode,
    closing: ?*AstNode,
};

pub const InvalidData = struct {
    info: BracketInfo,
    missing: SmallImmutableSet,
};

/// Stores up to 3 children inline (covering every valid (2,3) tree node with
/// zero secondary allocations) and spills to a heap slice only for arbitrary-
/// length lists used by `flattenLists` and unit tests.
pub const ListData = struct {
    storage: extern union {
        inline_buf: [3]*AstNode,
        heap: extern struct {
            ptr: [*]*AstNode,
            cap: usize,
        },
    } = .{ .inline_buf = undefined },
    len: u32 = 0,
    is_heap: bool = false,
    mutable: bool = true,
    cached_min_indentation: i64 = -1,

    pub fn items(self: *const ListData) []const *AstNode {
        if (self.is_heap) return self.storage.heap.ptr[0..self.len];
        return self.storage.inline_buf[0..self.len];
    }

    pub fn itemsMut(self: *ListData) []*AstNode {
        if (self.is_heap) return self.storage.heap.ptr[0..self.len];
        return self.storage.inline_buf[0..self.len];
    }

    fn initSlice(allocator: Allocator, src: []const *AstNode) !ListData {
        var list = ListData{};
        if (src.len <= 3) {
            @memcpy(list.storage.inline_buf[0..src.len], src);
            list.len = @intCast(src.len);
        } else {
            const buf = try allocator.alloc(*AstNode, src.len);
            @memcpy(buf, src);
            list.storage = .{ .heap = .{ .ptr = buf.ptr, .cap = buf.len } };
            list.len = @intCast(src.len);
            list.is_heap = true;
        }
        return list;
    }

    fn appendInline(self: *ListData, node: *AstNode) void {
        if (!self.is_heap and self.len < 3) {
            self.storage.inline_buf[self.len] = node;
            self.len += 1;
            return;
        }
        if (self.is_heap and self.len < self.storage.heap.cap) {
            self.storage.heap.ptr[self.len] = node;
            self.len += 1;
            return;
        }
        unreachable;
    }

    fn prependInline(self: *ListData, node: *AstNode) void {
        if (!self.is_heap and self.len < 3) {
            var i: usize = self.len;
            while (i > 0) : (i -= 1) {
                self.storage.inline_buf[i] = self.storage.inline_buf[i - 1];
            }
            self.storage.inline_buf[0] = node;
            self.len += 1;
            return;
        }
        if (self.is_heap and self.len < self.storage.heap.cap) {
            var i: usize = self.len;
            while (i > 0) : (i -= 1) {
                self.storage.heap.ptr[i] = self.storage.heap.ptr[i - 1];
            }
            self.storage.heap.ptr[0] = node;
            self.len += 1;
            return;
        }
        unreachable;
    }

    fn popChild(self: *ListData) ?*AstNode {
        if (self.len == 0) return null;
        self.len -= 1;
        return if (self.is_heap) self.storage.heap.ptr[self.len] else self.storage.inline_buf[self.len];
    }

    fn removeFirst(self: *ListData) ?*AstNode {
        if (self.len == 0) return null;
        const slice = self.itemsMut();
        const first = slice[0];
        for (0..slice.len - 1) |i| slice[i] = slice[i + 1];
        self.len -= 1;
        return first;
    }
};

/// Pooled storage for `AstNode`s. A `BracketPairsTree` owns one persistent
/// `NodeRegion` so dead nodes released by incremental edits are immediately
/// recycled by `MemoryPool(AstNode)` without spawning per-edit arenas.
/// Standalone parses (`parseDocument` / `parseTokens`) create an unowned region
/// that destroys itself once its last live node is released.
pub const NodeRegion = struct {
    allocator: Allocator,
    nodes: std.heap.MemoryPool(AstNode) = .empty,
    meta_arena: std.heap.ArenaAllocator,
    bracket_metas: std.ArrayList(*const BracketData) = .empty,
    invalid_metas: std.ArrayList(*const InvalidData) = .empty,
    live_nodes: usize = 0,
    parsing: bool = true,
    owned: bool = false,
    retained_during_parse: std.ArrayList(*AstNode) = .empty,

    pub fn create(allocator: Allocator) !*NodeRegion {
        return createInternal(allocator, false);
    }

    pub fn createOwned(allocator: Allocator) !*NodeRegion {
        return createInternal(allocator, true);
    }

    fn createInternal(allocator: Allocator, owned: bool) !*NodeRegion {
        const self = try allocator.create(NodeRegion);
        self.* = .{
            .allocator = allocator,
            .meta_arena = .init(allocator),
            .owned = owned,
        };
        return self;
    }

    pub fn beginParse(self: *NodeRegion) void {
        self.parsing = true;
        self.retained_during_parse.clearRetainingCapacity();
    }

    pub fn retain(self: *NodeRegion, node: *AstNode) !*AstNode {
        std.debug.assert(self.parsing and node.region != null);
        if (!self.owned or node.region != self) {
            try self.retained_during_parse.append(self.allocator, node);
        }
        node.refs += 1;
        return node;
    }

    fn releaseDuringParse(self: *NodeRegion, node: *AstNode) void {
        if (!self.owned or node.region != self) {
            var i = self.retained_during_parse.items.len;
            while (i > 0) {
                i -= 1;
                if (self.retained_during_parse.items[i] == node) {
                    _ = self.retained_during_parse.swapRemove(i);
                    break;
                }
            }
        }
        node.release();
    }

    pub fn commit(self: *NodeRegion) void {
        self.retained_during_parse.clearRetainingCapacity();
        self.parsing = false;
        if (!self.owned) {
            self.retained_during_parse.deinit(self.allocator);
            self.retained_during_parse = .empty;
            if (self.live_nodes == 0) self.destroy();
        }
    }

    pub fn abort(self: *NodeRegion) void {
        for (self.retained_during_parse.items) |node| node.release();
        self.retained_during_parse.clearRetainingCapacity();
        self.parsing = false;
        if (!self.owned) {
            self.destroy();
        }
    }

    pub fn releaseOwner(self: *NodeRegion) void {
        self.owned = false;
        self.parsing = false;
        if (self.live_nodes == 0) self.destroy();
    }

    fn allocAstNode(self: *NodeRegion) !*AstNode {
        return try self.nodes.create(self.allocator);
    }

    fn internBracketData(self: *NodeRegion, token: Token) !*const BracketData {
        const info = token.bracket.?;
        for (self.bracket_metas.items) |meta| {
            if (meta.info.is_opening == info.is_opening and
                meta.info.colorized == info.colorized and
                meta.bracket_ids.eql(token.bracket_ids) and
                meta.colorized_bracket_ids.eql(token.colorized_bracket_ids) and
                std.mem.eql(u8, meta.info.bracket_text, info.bracket_text) and
                std.mem.eql(u8, meta.info.language_id, info.language_id))
            {
                return meta;
            }
        }
        const meta = try self.meta_arena.allocator().create(BracketData);
        meta.* = .{
            .info = info,
            .bracket_ids = token.bracket_ids,
            .colorized_bracket_ids = token.colorized_bracket_ids,
        };
        try self.bracket_metas.append(self.allocator, meta);
        return meta;
    }

    fn internInvalidData(self: *NodeRegion, token: Token) !*const InvalidData {
        const info = token.bracket.?;
        for (self.invalid_metas.items) |meta| {
            if (meta.info.is_opening == info.is_opening and
                meta.info.colorized == info.colorized and
                meta.missing.eql(token.bracket_ids) and
                std.mem.eql(u8, meta.info.bracket_text, info.bracket_text) and
                std.mem.eql(u8, meta.info.language_id, info.language_id))
            {
                return meta;
            }
        }
        const meta = try self.meta_arena.allocator().create(InvalidData);
        meta.* = .{
            .info = info,
            .missing = token.bracket_ids,
        };
        try self.invalid_metas.append(self.allocator, meta);
        return meta;
    }

    fn destroy(self: *NodeRegion) void {
        const allocator = self.allocator;
        self.retained_during_parse.deinit(allocator);
        self.bracket_metas.deinit(allocator);
        self.invalid_metas.deinit(allocator);
        self.nodes.deinit(allocator);
        self.meta_arena.deinit();
        allocator.destroy(self);
    }
};

pub const AstNode = struct {
    kind: NodeKind,
    list_height: u32,
    refs: u32 = 1,
    length: Length,
    region: ?*NodeRegion = null,
    missing: SmallImmutableSet,
    data: Data,

    pub fn release(self: *AstNode) void {
        const region = self.region orelse return;
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs != 0) return;
        switch (self.data) {
            .pair => |pair| {
                pair.opening.release();
                if (pair.child) |child_node| child_node.release();
                if (pair.closing) |closing| closing.release();
            },
            .list => |*list| {
                for (list.items()) |child_node| child_node.release();
                if (list.is_heap) {
                    region.allocator.free(list.storage.heap.ptr[0..list.storage.heap.cap]);
                }
            },
            else => {},
        }
        region.live_nodes -= 1;
        region.nodes.destroy(self);
        if (region.live_nodes == 0 and !region.parsing and !region.owned) region.destroy();
    }

    pub fn childrenLength(self: *const AstNode) usize {
        return switch (self.data) {
            .text, .bracket, .invalid_bracket => 0,
            .pair => blk: {
                const pair = self.data.pair;
                break :blk 1 + @as(usize, if (pair.child != null) 1 else 0) + @as(usize, if (pair.closing != null) 1 else 0);
            },
            .list => |*list| list.len,
        };
    }

    pub fn child(self: *const AstNode, index: usize) ?*AstNode {
        return switch (self.data) {
            .pair => |pair| switch (index) {
                0 => pair.opening,
                1 => pair.child,
                2 => pair.closing,
                else => null,
            },
            .list => |*list| if (index < list.len) list.items()[index] else null,
            else => null,
        };
    }

    pub fn clone(self: *const AstNode, allocator: Allocator) !*AstNode {
        const node = try allocator.create(AstNode);
        node.* = self.*;
        node.region = null;
        node.refs = 1;
        switch (self.data) {
            .text => {},
            .bracket => |meta| {
                const copy = try allocator.create(BracketData);
                copy.* = meta.*;
                node.data = .{ .bracket = copy };
            },
            .invalid_bracket => |meta| {
                const copy = try allocator.create(InvalidData);
                copy.* = meta.*;
                node.data = .{ .invalid_bracket = copy };
            },
            .pair => |pair| {
                node.data.pair.opening = try pair.opening.clone(allocator);
                node.data.pair.child = if (pair.child) |c| try c.clone(allocator) else null;
                node.data.pair.closing = if (pair.closing) |closing| try closing.clone(allocator) else null;
            },
            .list => |*list| {
                const src = list.items();
                if (src.len <= 3) {
                    var copy = ListData{ .len = @intCast(src.len), .mutable = true, .cached_min_indentation = list.cached_min_indentation };
                    for (src, 0..) |c, i| copy.storage.inline_buf[i] = try c.clone(allocator);
                    node.data = .{ .list = copy };
                } else {
                    const buf = try allocator.alloc(*AstNode, src.len);
                    for (src, 0..) |c, i| buf[i] = try c.clone(allocator);
                    node.data = .{ .list = .{
                        .storage = .{ .heap = .{ .ptr = buf.ptr, .cap = buf.len } },
                        .len = @intCast(src.len),
                        .is_heap = true,
                        .mutable = true,
                        .cached_min_indentation = list.cached_min_indentation,
                    } };
                }
            },
        }
        return node;
    }

    fn recomputeList(self: *AstNode) void {
        const list = &self.data.list;
        var length: Length = 0;
        var missing = SmallImmutableSet.empty();
        for (list.items()) |c| {
            length = lengthAdd(length, c.length);
            missing = missing.merge(c.missing);
        }
        self.length = length;
        self.missing = missing;
        list.cached_min_indentation = -1;
    }

    /// Consumes one reference. A shared list copies its immediate children,
    /// not the subtrees beneath them.
    pub fn toMutable(self: *AstNode, allocator: Allocator, region: ?*NodeRegion) !*AstNode {
        const owner = region orelse return self;
        if (self.region == owner and self.refs == 1) return self;
        const src = self.data.list.items();
        const list_copy = try ListData.initSlice(owner.allocator, src);
        for (src) |child_node| _ = try owner.retain(child_node);
        const node = try allocNodeIn(allocator, owner);
        node.* = self.*;
        node.region = owner;
        node.refs = 1;
        node.data = .{ .list = list_copy };
        owner.live_nodes += 1;
        owner.releaseDuringParse(self);
        return node;
    }

    pub fn makeLastElementMutable(self: *AstNode, allocator: Allocator, region: ?*NodeRegion) !?*AstNode {
        if (self.data != .list or self.data.list.len == 0) return null;
        const children = self.data.list.itemsMut();
        const item = &children[children.len - 1];
        if (item.*.data == .list) item.* = try item.*.toMutable(allocator, region);
        return item.*;
    }

    pub fn makeFirstElementMutable(self: *AstNode, allocator: Allocator, region: ?*NodeRegion) !?*AstNode {
        if (self.data != .list or self.data.list.len == 0) return null;
        const children = self.data.list.itemsMut();
        const item = &children[0];
        if (item.*.data == .list) item.* = try item.*.toMutable(allocator, region);
        return item.*;
    }

    pub fn appendChildOfSameHeight(self: *AstNode, node: *AstNode) void {
        const list = &self.data.list;
        list.appendInline(node);
        // A descendant may have split immediately before insertion, so
        // upstream recomputes from the current children, not the old length.
        self.recomputeList();
    }

    pub fn unappendChild(self: *AstNode) ?*AstNode {
        const list = &self.data.list;
        const removed = list.popChild() orelse return null;
        self.recomputeList();
        return removed;
    }

    pub fn prependChildOfSameHeight(self: *AstNode, node: *AstNode) void {
        const list = &self.data.list;
        list.prependInline(node);
        self.recomputeList();
    }

    pub fn unprependChild(self: *AstNode) ?*AstNode {
        const list = &self.data.list;
        const removed = list.removeFirst() orelse return null;
        self.recomputeList();
        return removed;
    }

    pub fn handleChildrenChanged(self: *AstNode) void {
        self.recomputeList();
    }

    pub fn flattenLists(self: *AstNode, allocator: Allocator) !*AstNode {
        switch (self.data) {
            .list => |*list| {
                var flattened: std.ArrayList(*AstNode) = .empty;
                defer flattened.deinit(allocator);
                for (list.items()) |c| {
                    const normalized = try c.flattenLists(allocator);
                    if (normalized.data == .list) {
                        try flattened.appendSlice(allocator, normalized.data.list.items());
                    } else {
                        try flattened.append(allocator, normalized);
                    }
                }
                return try makeList(allocator, flattened.items, if (flattened.items.len > 0) flattened.items[0].list_height else 0);
            },
            else => return self,
        }
    }

    pub fn canBeReused(self: *const AstNode, opened: SmallImmutableSet) bool {
        return switch (self.data) {
            .text => true,
            .invalid_bracket => false,
            .bracket => false,
            .pair => |pair| pair.closing != null and !opened.intersects(self.missing),
            .list => |*list| list.len > 0 and !opened.intersects(self.missing),
        };
    }
};

/// Upstream uses `Number.MAX_SAFE_INTEGER` for "no indentation found".
pub const max_safe_integer: i64 = 9007199254740991;

/// Upstream `AstNode.computeMinIndentation`.
///
/// The minimum visible column of the first non-whitespace character in the
/// subtree's text. Text nodes that start mid-line contribute nothing for that
/// first line (the tokenizer guarantees they have no partial indentation).
/// Bracket leaf nodes contribute nothing.
pub fn computeMinIndentation(node: *AstNode, offset: Length, model: *TextModel) anyerror!i64 {
    switch (node.data) {
        .text => {
            const start_line_count = lengthLineCount(offset);
            const start_column_count = lengthColumnCount(offset);
            const start_line_number = (if (start_column_count == 0) start_line_count else start_line_count + 1) + 1;
            const end_line_number = lengthLineCount(lengthAdd(offset, node.length)) + 1;

            var result = max_safe_integer;
            var line_number = start_line_number;
            while (line_number <= end_line_number) : (line_number += 1) {
                const first_non_ws_column = try model.getLineFirstNonWhitespaceColumn(line_number);
                if (first_non_ws_column == 0) continue;

                const line_content = try model.getLineContent(line_number);
                defer line_content.deinit();
                const visible_column = CursorColumns.visibleColumnFromColumn(
                    line_content.items,
                    first_non_ws_column,
                    model.getOptions().tabSize,
                );
                result = @min(result, @as(i64, @intCast(visible_column)));
            }
            return result;
        },
        .bracket, .invalid_bracket => return max_safe_integer,
        .pair => |pair| {
            if (pair.child) |child| {
                return computeMinIndentation(child, lengthAdd(offset, pair.opening.length), model);
            }
            return max_safe_integer;
        },
        .list => |*list| {
            if (list.cached_min_indentation != -1) {
                return list.cached_min_indentation;
            }

            var min_indentation = max_safe_integer;
            var child_offset = offset;
            for (list.items()) |child| {
                min_indentation = @min(min_indentation, try computeMinIndentation(child, child_offset, model));
                child_offset = lengthAdd(child_offset, child.length);
            }

            list.cached_min_indentation = min_indentation;
            return min_indentation;
        },
    }
}

pub fn allocNode(allocator: Allocator) !*AstNode {
    return try allocator.create(AstNode);
}

fn allocNodeIn(allocator: Allocator, region: ?*NodeRegion) !*AstNode {
    if (region) |owner| return try owner.allocAstNode();
    return try allocator.create(AstNode);
}

pub fn makeText(allocator: Allocator, length: Length) !*AstNode {
    return makeTextIn(allocator, length, null);
}

pub fn makeTextIn(allocator: Allocator, length: Length, region: ?*NodeRegion) !*AstNode {
    const node = try allocNodeIn(allocator, region);
    node.* = .{ .kind = .text, .length = length, .list_height = 0, .missing = SmallImmutableSet.empty(), .data = .{ .text = {} } };
    node.region = region;
    if (region) |owner| owner.live_nodes += 1;
    return node;
}

pub fn makeBracket(allocator: Allocator, token: Token) !*AstNode {
    return makeBracketIn(allocator, token, null);
}

pub fn makeBracketIn(allocator: Allocator, token: Token, region: ?*NodeRegion) !*AstNode {
    const meta: *const BracketData = if (region) |owner|
        try owner.internBracketData(token)
    else blk: {
        const m = try allocator.create(BracketData);
        m.* = .{
            .info = token.bracket.?,
            .bracket_ids = token.bracket_ids,
            .colorized_bracket_ids = token.colorized_bracket_ids,
        };
        break :blk m;
    };
    const node = try allocNodeIn(allocator, region);
    node.* = .{
        .kind = .bracket,
        .length = token.length,
        .list_height = 0,
        .missing = SmallImmutableSet.empty(),
        .data = .{ .bracket = meta },
    };
    node.region = region;
    if (region) |owner| owner.live_nodes += 1;
    return node;
}

pub fn makeInvalid(allocator: Allocator, token: Token) !*AstNode {
    return makeInvalidIn(allocator, token, null);
}

pub fn makeInvalidIn(allocator: Allocator, token: Token, region: ?*NodeRegion) !*AstNode {
    const meta: *const InvalidData = if (region) |owner|
        try owner.internInvalidData(token)
    else blk: {
        const m = try allocator.create(InvalidData);
        m.* = .{
            .info = token.bracket.?,
            .missing = token.bracket_ids,
        };
        break :blk m;
    };
    const node = try allocNodeIn(allocator, region);
    node.* = .{
        .kind = .invalid_bracket,
        .length = token.length,
        .list_height = 0,
        .missing = token.bracket_ids,
        .data = .{ .invalid_bracket = meta },
    };
    node.region = region;
    if (region) |owner| owner.live_nodes += 1;
    return node;
}

pub fn makePair(allocator: Allocator, opening: *AstNode, child: *AstNode, closing: ?*AstNode) !*AstNode {
    return makePairIn(allocator, opening, child, closing, null);
}

pub fn makePairIn(allocator: Allocator, opening: *AstNode, child: *AstNode, closing: ?*AstNode, region: ?*NodeRegion) !*AstNode {
    const node = try allocNodeIn(allocator, region);
    var length = opening.length;
    length = lengthAdd(length, child.length);
    if (closing) |c| length = lengthAdd(length, c.length);
    node.* = .{
        .kind = .pair,
        .length = length,
        .list_height = 0,
        .missing = child.missing,
        .data = .{ .pair = .{ .opening = opening, .child = child, .closing = closing } },
    };
    node.region = region;
    if (region) |owner| owner.live_nodes += 1;
    return node;
}

pub fn makeList(allocator: Allocator, items: []const *AstNode, height: u32) !*AstNode {
    return makeListIn(allocator, items, height, null);
}

pub fn makeListIn(allocator: Allocator, items: []const *AstNode, height: u32, region: ?*NodeRegion) !*AstNode {
    const slice_alloc = if (region) |owner| owner.allocator else allocator;
    const list_data = try ListData.initSlice(slice_alloc, items);
    var length: Length = 0;
    var missing = SmallImmutableSet.empty();
    for (items) |item| {
        length = lengthAdd(length, item.length);
        missing = missing.merge(item.missing);
    }
    const node = try allocNodeIn(allocator, region);
    node.* = .{
        .kind = .list,
        .length = length,
        .list_height = height,
        .missing = missing,
        .data = .{ .list = list_data },
    };
    node.region = region;
    if (region) |owner| owner.live_nodes += 1;
    return node;
}

pub fn makeEmptyList(allocator: Allocator) !*AstNode {
    return try makeList(allocator, &[_]*AstNode{}, 0);
}

/// Upstream `ListAstNode.create23`.
pub fn create23(allocator: Allocator, item1: *AstNode, item2: *AstNode, item3: ?*AstNode) !*AstNode {
    return create23In(allocator, item1, item2, item3, null);
}

pub fn create23In(allocator: Allocator, item1: *AstNode, item2: *AstNode, item3: ?*AstNode, region: ?*NodeRegion) !*AstNode {
    if (item1.list_height != item2.list_height) return error.InvalidListHeights;
    if (item3) |third| {
        if (item1.list_height != third.list_height) return error.InvalidListHeights;
    }
    var list_data = ListData{};
    list_data.storage.inline_buf[0] = item1;
    list_data.storage.inline_buf[1] = item2;
    var length = lengthAdd(item1.length, item2.length);
    var missing = item1.missing.merge(item2.missing);
    if (item3) |third| {
        list_data.storage.inline_buf[2] = third;
        list_data.len = 3;
        length = lengthAdd(length, third.length);
        missing = missing.merge(third.missing);
    } else {
        list_data.len = 2;
    }
    const node = try allocNodeIn(allocator, region);
    node.* = .{
        .kind = .list,
        .length = length,
        .list_height = item1.list_height + 1,
        .missing = missing,
        .data = .{ .list = list_data },
    };
    node.region = region;
    if (region) |owner| owner.live_nodes += 1;
    return node;
}
