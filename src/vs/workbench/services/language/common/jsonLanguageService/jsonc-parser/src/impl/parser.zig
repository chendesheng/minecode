// Port of `node-jsonc-parser/src/impl/parser.ts`.
//
// All offsets, lengths, and character columns are 0-based UTF-8 byte counts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const scanner_mod = @import("scanner.zig");
const main = @import("../main.zig");
const JSONPath = main.JSONPath;
const JSONVisitor = main.JSONVisitor;
const JsonValue = main.JsonValue;
const Location = main.Location;
const Node = main.Node;
const NodeType = main.NodeType;
const ParseError = main.ParseError;
const ParseErrorCode = main.ParseErrorCode;
const ParseOptions = main.ParseOptions;
const ScanError = main.ScanError;
const Segment = main.Segment;
const SyntaxKind = main.SyntaxKind;

pub fn getLocation(allocator: Allocator, text: []const u8, position: usize) !Location {
    const State = struct {
        allocator: Allocator,
        position: usize,
        segments: std.ArrayListUnmanaged(Segment) = .empty,
        has_previous: bool = false,
        previous_node: Node = .{
            .type = .object,
            .offset = 0,
            .length = 0,
        },
        is_at_property_key: bool = false,
        stopped: bool = false,

        fn setPreviousNode(self: *@This(), val: ?JsonValue, offset: usize, length: usize, node_type: NodeType) !void {
            if (self.has_previous) {
                if (self.previous_node.value) |*prev_val| prev_val.deinit(self.allocator);
            }
            self.previous_node = .{
                .type = node_type,
                .value = if (val) |v| try v.clone(self.allocator) else null,
                .offset = offset,
                .length = length,
                .colon_offset = null,
            };
            self.has_previous = true;
        }

        fn clearPreviousNode(self: *@This()) void {
            if (self.has_previous) {
                if (self.previous_node.value) |*prev_val| prev_val.deinit(self.allocator);
                self.previous_node.value = null;
                self.has_previous = false;
            }
        }

        fn deinitSegment(self: *@This(), seg: Segment) void {
            switch (seg) {
                .property => |s| self.allocator.free(s),
                .index => {},
            }
        }

        fn onObjectBegin(ctx: *anyopaque, offset: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.stopped) return false;
            if (self.position <= offset) {
                self.stopped = true;
                return false;
            }
            self.clearPreviousNode();
            self.is_at_property_key = self.position > offset;
            try self.segments.append(self.allocator, .{ .property = try self.allocator.dupe(u8, "") });
            return true;
        }

        fn onObjectProperty(ctx: *anyopaque, name: []const u8, offset: usize, length: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.stopped) return;
            if (self.position < offset) {
                self.stopped = true;
                return;
            }
            try self.setPreviousNode(.{ .string = name }, offset, length, .property);
            if (self.segments.items.len > 0) {
                self.deinitSegment(self.segments.items[self.segments.items.len - 1]);
                self.segments.items[self.segments.items.len - 1] = .{ .property = try self.allocator.dupe(u8, name) };
            }
            if (self.position <= offset + length) {
                self.stopped = true;
            }
        }

        fn onObjectEnd(ctx: *anyopaque, offset: usize, _: usize, _: usize, _: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.stopped) return;
            if (self.position <= offset) {
                self.stopped = true;
                return;
            }
            self.clearPreviousNode();
            if (self.segments.pop()) |seg| self.deinitSegment(seg);
        }

        fn onArrayBegin(ctx: *anyopaque, offset: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.stopped) return false;
            if (self.position <= offset) {
                self.stopped = true;
                return false;
            }
            self.clearPreviousNode();
            try self.segments.append(self.allocator, .{ .index = 0 });
            return true;
        }

        fn onArrayEnd(ctx: *anyopaque, offset: usize, _: usize, _: usize, _: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.stopped) return;
            if (self.position <= offset) {
                self.stopped = true;
                return;
            }
            self.clearPreviousNode();
            if (self.segments.pop()) |seg| self.deinitSegment(seg);
        }

        fn onLiteralValue(ctx: *anyopaque, val: JsonValue, offset: usize, length: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.stopped) return;
            if (self.position < offset) {
                self.stopped = true;
                return;
            }
            try self.setPreviousNode(val, offset, length, getNodeType(val));
            if (self.position <= offset + length) {
                self.stopped = true;
            }
        }

        fn onSeparator(ctx: *anyopaque, sep: u8, offset: usize, _: usize, _: usize, _: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.stopped) return;
            if (self.position <= offset) {
                self.stopped = true;
                return;
            }
            if (sep == ':' and self.has_previous and self.previous_node.type == .property) {
                self.previous_node.colon_offset = offset;
                self.is_at_property_key = false;
                self.clearPreviousNode();
            } else if (sep == ',') {
                if (self.segments.items.len > 0) {
                    const last = &self.segments.items[self.segments.items.len - 1];
                    switch (last.*) {
                        .index => |*idx| idx.* += 1,
                        .property => |old| {
                            self.allocator.free(old);
                            self.is_at_property_key = true;
                            last.* = .{ .property = try self.allocator.dupe(u8, "") };
                        },
                    }
                }
                self.clearPreviousNode();
            }
        }
    };

    var state = State{
        .allocator = allocator,
        .position = position,
    };
    errdefer {
        for (state.segments.items) |seg| state.deinitSegment(seg);
        state.segments.deinit(allocator);
        state.clearPreviousNode();
    }

    _ = try visit(allocator, text, .{
        .context = &state,
        .onObjectBegin = State.onObjectBegin,
        .onObjectProperty = State.onObjectProperty,
        .onObjectEnd = State.onObjectEnd,
        .onArrayBegin = State.onArrayBegin,
        .onArrayEnd = State.onArrayEnd,
        .onLiteralValue = State.onLiteralValue,
        .onSeparator = State.onSeparator,
    }, .{});

    var prev_ptr: ?*Node = null;
    if (state.has_previous) {
        prev_ptr = try allocator.create(Node);
        prev_ptr.?.* = state.previous_node;
        state.has_previous = false;
    }

    return .{
        .path = try state.segments.toOwnedSlice(allocator),
        .previous_node = prev_ptr,
        .is_at_property_key = state.is_at_property_key,
    };
}

pub fn parse(allocator: Allocator, text: []const u8, errors: ?*std.ArrayListUnmanaged(ParseError), options: ParseOptions) !?JsonValue {
    const Frame = union(enum) {
        array: std.ArrayListUnmanaged(JsonValue),
        object: std.StringArrayHashMapUnmanaged(JsonValue),
    };

    const State = struct {
        allocator: Allocator,
        errors: ?*std.ArrayListUnmanaged(ParseError),
        current_property: ?[]u8 = null,
        stack: std.ArrayListUnmanaged(Frame) = .empty,

        fn deinit(self: *@This()) void {
            if (self.current_property) |p| self.allocator.free(p);
            for (self.stack.items) |*frame| {
                switch (frame.*) {
                    .array => |*arr| {
                        for (arr.items) |*item| item.deinit(self.allocator);
                        arr.deinit(self.allocator);
                    },
                    .object => |*obj| {
                        var it = obj.iterator();
                        while (it.next()) |entry| {
                            self.allocator.free(entry.key_ptr.*);
                            entry.value_ptr.deinit(self.allocator);
                        }
                        obj.deinit(self.allocator);
                    },
                }
            }
            self.stack.deinit(self.allocator);
        }

        fn pushValue(self: *@This(), owned_value: JsonValue) !void {
            var val = owned_value;
            errdefer val.deinit(self.allocator);
            const top = &self.stack.items[self.stack.items.len - 1];
            switch (top.*) {
                .array => |*arr| {
                    try arr.append(self.allocator, val);
                },
                .object => |*obj| {
                    if (self.current_property) |prop| {
                        self.current_property = null;
                        if (obj.fetchSwapRemove(prop)) |old| {
                            // Overwrite existing property, keeping insertion order if updating in place.
                            // Re-insert? Actually `getPtr` updates in place!
                            self.allocator.free(old.key);
                            var old_val = old.value;
                            old_val.deinit(self.allocator);
                        }
                        try obj.put(self.allocator, prop, val);
                    } else {
                        val.deinit(self.allocator);
                    }
                },
            }
        }

        fn pushValuePreservingOrder(self: *@This(), owned_value: JsonValue) !void {
            var val = owned_value;
            errdefer val.deinit(self.allocator);
            const top = &self.stack.items[self.stack.items.len - 1];
            switch (top.*) {
                .array => |*arr| {
                    try arr.append(self.allocator, val);
                },
                .object => |*obj| {
                    if (self.current_property) |prop| {
                        self.current_property = null;
                        if (obj.getPtr(prop)) |existing| {
                            existing.deinit(self.allocator);
                            existing.* = val;
                            self.allocator.free(prop);
                        } else {
                            errdefer self.allocator.free(prop);
                            try obj.put(self.allocator, prop, val);
                        }
                    } else {
                        val.deinit(self.allocator);
                    }
                },
            }
        }

        fn onObjectBegin(ctx: *anyopaque, _: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // Reserve property on parent before pushing frame: we store pending property in a separate stack or attach on end.
            // Wait: in JS, `onValue(object)` attaches the empty object immediately (consuming currentProperty) and pushes previousParent.
            // In Zig we can attach on end if we keep a property stack!
            try self.stack.append(self.allocator, .{ .object = .empty });
            return true;
        }
    };
    _ = State;

    // Cleaner: mirror JS by maintaining a parallel pending_keys stack for object/array frames.
    const ParseState = struct {
        allocator: Allocator,
        errors: ?*std.ArrayListUnmanaged(ParseError),
        current_property: ?[]u8 = null,
        frames: std.ArrayListUnmanaged(Frame) = .empty,
        pending_keys: std.ArrayListUnmanaged(?[]u8) = .empty,

        fn deinit(self: *@This()) void {
            if (self.current_property) |p| self.allocator.free(p);
            for (self.pending_keys.items) |pk| {
                if (pk) |k| self.allocator.free(k);
            }
            self.pending_keys.deinit(self.allocator);
            for (self.frames.items) |*frame| {
                switch (frame.*) {
                    .array => |*arr| {
                        for (arr.items) |*item| item.deinit(self.allocator);
                        arr.deinit(self.allocator);
                    },
                    .object => |*obj| {
                        var it = obj.iterator();
                        while (it.next()) |entry| {
                            self.allocator.free(entry.key_ptr.*);
                            entry.value_ptr.deinit(self.allocator);
                        }
                        obj.deinit(self.allocator);
                    },
                }
            }
            self.frames.deinit(self.allocator);
        }

        fn attachToParent(self: *@This(), parent_idx: usize, key: ?[]u8, val_in: JsonValue) !void {
            var val = val_in;
            errdefer val.deinit(self.allocator);
            const parent = &self.frames.items[parent_idx];
            switch (parent.*) {
                .array => |*arr| {
                    if (key) |k| self.allocator.free(k);
                    try arr.append(self.allocator, val);
                },
                .object => |*obj| {
                    if (key) |prop| {
                        if (obj.getPtr(prop)) |existing| {
                            existing.deinit(self.allocator);
                            existing.* = val;
                            self.allocator.free(prop);
                        } else {
                            errdefer self.allocator.free(prop);
                            try obj.put(self.allocator, prop, val);
                        }
                    } else {
                        val.deinit(self.allocator);
                    }
                },
            }
        }

        fn onObjectBegin(ctx: *anyopaque, _: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const key = self.current_property;
            self.current_property = null;
            errdefer if (key) |k| self.allocator.free(k);
            try self.pending_keys.append(self.allocator, key);
            try self.frames.append(self.allocator, .{ .object = .empty });
            return true;
        }

        fn onObjectProperty(ctx: *anyopaque, name: []const u8, _: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.current_property) |old| self.allocator.free(old);
            self.current_property = try self.allocator.dupe(u8, name);
        }

        fn onObjectEnd(ctx: *anyopaque, _: usize, _: usize, _: usize, _: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.current_property) |old| {
                self.allocator.free(old);
                self.current_property = null;
            }
            const frame = self.frames.pop().?;
            const key = self.pending_keys.pop().?;
            try self.attachToParent(self.frames.items.len - 1, key, .{ .object = frame.object });
        }

        fn onArrayBegin(ctx: *anyopaque, _: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const key = self.current_property;
            self.current_property = null;
            errdefer if (key) |k| self.allocator.free(k);
            try self.pending_keys.append(self.allocator, key);
            try self.frames.append(self.allocator, .{ .array = .empty });
            return true;
        }

        fn onArrayEnd(ctx: *anyopaque, _: usize, _: usize, _: usize, _: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.current_property) |old| {
                self.allocator.free(old);
                self.current_property = null;
            }
            var frame = self.frames.pop().?;
            const key = self.pending_keys.pop().?;
            const items = try frame.array.toOwnedSlice(self.allocator);
            try self.attachToParent(self.frames.items.len - 1, key, .{ .array = items });
        }

        fn onLiteralValue(ctx: *anyopaque, val: JsonValue, _: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const key = self.current_property;
            self.current_property = null;
            errdefer if (key) |k| self.allocator.free(k);
            const cloned = try val.clone(self.allocator);
            try self.attachToParent(self.frames.items.len - 1, key, cloned);
        }

        fn onError(ctx: *anyopaque, err_code: ParseErrorCode, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.errors) |errs| {
                try errs.append(self.allocator, .{
                    .@"error" = err_code,
                    .offset = offset,
                    .length = length,
                    .start_line = start_line,
                    .start_character = start_character,
                });
            }
        }
    };

    var state = ParseState{
        .allocator = allocator,
        .errors = errors,
    };
    defer state.deinit();
    try state.frames.append(allocator, .{ .array = .empty });

    _ = try visit(allocator, text, .{
        .context = &state,
        .onObjectBegin = ParseState.onObjectBegin,
        .onObjectProperty = ParseState.onObjectProperty,
        .onObjectEnd = ParseState.onObjectEnd,
        .onArrayBegin = ParseState.onArrayBegin,
        .onArrayEnd = ParseState.onArrayEnd,
        .onLiteralValue = ParseState.onLiteralValue,
        .onError = ParseState.onError,
    }, options);

    const root_arr = &state.frames.items[0].array;
    if (root_arr.items.len == 0) return null;
    const result = root_arr.items[0];
    // Move ownership out of root_arr[0]
    root_arr.items[0] = .null;
    return result;
}

pub fn parseTree(allocator: Allocator, text: []const u8, errors: ?*std.ArrayListUnmanaged(ParseError), options: ParseOptions) !?*Node {
    const TreeNodeBuilder = struct {
        node: *Node,
        children: std.ArrayListUnmanaged(*Node) = .empty,
        parent: ?*@This() = null,
    };

    const State = struct {
        allocator: Allocator,
        errors: ?*std.ArrayListUnmanaged(ParseError),
        current: *TreeNodeBuilder,
        all_builders: std.ArrayListUnmanaged(*TreeNodeBuilder) = .empty,

        fn deinitBuilders(self: *@This(), free_nodes: bool) void {
            for (self.all_builders.items) |b| {
                if (free_nodes) {
                    if (b.node.value) |*v| v.deinit(self.allocator);
                    if (b.node.children) |ch| self.allocator.free(ch);
                    self.allocator.destroy(b.node);
                }
                b.children.deinit(self.allocator);
                self.allocator.destroy(b);
            }
            self.all_builders.deinit(self.allocator);
        }

        fn createNode(self: *@This(), node_data: Node, has_children: bool) !*TreeNodeBuilder {
            const node = try self.allocator.create(Node);
            errdefer self.allocator.destroy(node);
            node.* = node_data;
            const b = try self.allocator.create(TreeNodeBuilder);
            errdefer self.allocator.destroy(b);
            b.* = .{ .node = node, .parent = if (has_children) self.current else null };
            try self.all_builders.append(self.allocator, b);
            try self.current.children.append(self.allocator, node);
            return b;
        }

        fn ensurePropertyComplete(self: *@This(), end_offset: usize) void {
            if (self.current.node.type == .property) {
                self.current.node.length = end_offset - self.current.node.offset;
                self.current = self.current.parent.?;
            }
        }

        fn onObjectBegin(ctx: *anyopaque, offset: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.current = try self.createNode(.{
                .type = .object,
                .offset = offset,
                .length = 0,
                .parent = self.current.node,
                .children = &.{},
            }, true);
            return true;
        }

        fn onObjectProperty(ctx: *anyopaque, name: []const u8, offset: usize, length: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.current = try self.createNode(.{
                .type = .property,
                .offset = offset,
                .length = 0,
                .parent = self.current.node,
                .children = &.{},
            }, true);
            const dup_name = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(dup_name);
            _ = try self.createNode(.{
                .type = .string,
                .value = .{ .string = dup_name },
                .offset = offset,
                .length = length,
                .parent = self.current.node,
            }, false);
        }

        fn onObjectEnd(ctx: *anyopaque, offset: usize, length: usize, _: usize, _: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.ensurePropertyComplete(offset + length);
            self.current.node.length = offset + length - self.current.node.offset;
            self.current = self.current.parent.?;
            self.ensurePropertyComplete(offset + length);
        }

        fn onArrayBegin(ctx: *anyopaque, offset: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.current = try self.createNode(.{
                .type = .array,
                .offset = offset,
                .length = 0,
                .parent = self.current.node,
                .children = &.{},
            }, true);
            return true;
        }

        fn onArrayEnd(ctx: *anyopaque, offset: usize, length: usize, _: usize, _: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.current.node.length = offset + length - self.current.node.offset;
            self.current = self.current.parent.?;
            self.ensurePropertyComplete(offset + length);
        }

        fn onLiteralValue(ctx: *anyopaque, val: JsonValue, offset: usize, length: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var cloned = try val.clone(self.allocator);
            errdefer cloned.deinit(self.allocator);
            _ = try self.createNode(.{
                .type = getNodeType(cloned),
                .value = cloned,
                .offset = offset,
                .length = length,
                .parent = self.current.node,
            }, false);
            self.ensurePropertyComplete(offset + length);
        }

        fn onSeparator(ctx: *anyopaque, sep: u8, offset: usize, _: usize, _: usize, _: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.current.node.type == .property) {
                if (sep == ':') {
                    self.current.node.colon_offset = offset;
                } else if (sep == ',') {
                    self.ensurePropertyComplete(offset);
                }
            }
        }

        fn onError(ctx: *anyopaque, err_code: ParseErrorCode, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.errors) |errs| {
                try errs.append(self.allocator, .{
                    .@"error" = err_code,
                    .offset = offset,
                    .length = length,
                    .start_line = start_line,
                    .start_character = start_character,
                });
            }
        }
    };

    const root_node = try allocator.create(Node);
    root_node.* = .{ .type = .array, .offset = 0, .length = 0, .children = &.{} };
    const root_builder = try allocator.create(TreeNodeBuilder);
    root_builder.* = .{ .node = root_node };

    var state = State{
        .allocator = allocator,
        .errors = errors,
        .current = root_builder,
    };
    try state.all_builders.append(allocator, root_builder);
    errdefer state.deinitBuilders(true);

    _ = try visit(allocator, text, .{
        .context = &state,
        .onObjectBegin = State.onObjectBegin,
        .onObjectProperty = State.onObjectProperty,
        .onObjectEnd = State.onObjectEnd,
        .onArrayBegin = State.onArrayBegin,
        .onArrayEnd = State.onArrayEnd,
        .onLiteralValue = State.onLiteralValue,
        .onSeparator = State.onSeparator,
        .onError = State.onError,
    }, options);

    // Finalize children slices on every container node.
    for (state.all_builders.items) |b| {
        if (b.node.children != null) {
            if (b.children.items.len > 0) {
                b.node.children = try b.children.toOwnedSlice(allocator);
            } else {
                b.node.children = &.{};
            }
        }
    }

    const result: ?*Node = if (root_node.children) |ch| (if (ch.len > 0) ch[0] else null) else null;
    if (result) |r| {
        r.parent = null;
        // Free any extra sibling nodes attached to the artificial root (if malformed trailing tokens happened).
        if (root_node.children) |ch| {
            for (ch[1..]) |extra| extra.deinit(allocator);
        }
    }
    if (root_node.children) |ch| {
        if (ch.len > 0) allocator.free(ch);
    }
    allocator.destroy(root_node);
    // Free builder wrappers without freeing the returned tree nodes.
    for (state.all_builders.items) |b| {
        b.children.deinit(allocator);
        allocator.destroy(b);
    }
    state.all_builders.deinit(allocator);

    return result;
}

pub fn findNodeAtLocation(root: ?*const Node, path: []const Segment) ?*const Node {
    var node = root orelse return null;
    for (path) |segment| {
        switch (segment) {
            .property => |key| {
                if (node.type != .object) return null;
                const children = node.children orelse return null;
                var found = false;
                for (children) |prop_node| {
                    if (prop_node.children) |prop_children| {
                        if (prop_children.len == 2) {
                            if (prop_children[0].value) |v| {
                                if (v == .string and std.mem.eql(u8, v.string, key)) {
                                    node = prop_children[1];
                                    found = true;
                                    break;
                                }
                            }
                        }
                    }
                }
                if (!found) return null;
            },
            .index => |idx| {
                if (node.type != .array or idx < 0) return null;
                const children = node.children orelse return null;
                const uidx: usize = @intCast(idx);
                if (uidx >= children.len) return null;
                node = children[uidx];
            },
        }
    }
    return node;
}

pub fn getNodePath(allocator: Allocator, node: *const Node) ![]Segment {
    var path: std.ArrayListUnmanaged(Segment) = .empty;
    errdefer {
        for (path.items) |seg| {
            if (seg == .property) allocator.free(seg.property);
        }
        path.deinit(allocator);
    }
    try collectNodePath(allocator, node, &path);
    return path.toOwnedSlice(allocator);
}

fn collectNodePath(allocator: Allocator, node: *const Node, out: *std.ArrayListUnmanaged(Segment)) !void {
    const parent = node.parent orelse return;
    const parent_children = parent.children orelse return;
    try collectNodePath(allocator, parent, out);
    if (parent.type == .property) {
        if (parent_children.len > 0) {
            if (parent_children[0].value) |v| {
                if (v == .string) {
                    try out.append(allocator, .{ .property = try allocator.dupe(u8, v.string) });
                }
            }
        }
    } else if (parent.type == .array) {
        for (parent_children, 0..) |child, i| {
            if (child == node) {
                try out.append(allocator, .{ .index = @intCast(i) });
                break;
            }
        }
    }
}

pub fn getNodeValue(allocator: Allocator, node: *const Node) !?JsonValue {
    switch (node.type) {
        .array => {
            const children = node.children orelse &[_]*Node{};
            var arr = try allocator.alloc(JsonValue, children.len);
            var built: usize = 0;
            errdefer {
                for (arr[0..built]) |*v| v.deinit(allocator);
                allocator.free(arr);
            }
            for (children, 0..) |child, i| {
                arr[i] = (try getNodeValue(allocator, child)) orelse .null;
                built = i + 1;
            }
            return .{ .array = arr };
        },
        .object => {
            var obj: std.StringArrayHashMapUnmanaged(JsonValue) = .empty;
            errdefer {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    entry.value_ptr.deinit(allocator);
                }
                obj.deinit(allocator);
            }
            const children = node.children orelse &[_]*Node{};
            for (children) |prop| {
                const prop_children = prop.children orelse continue;
                if (prop_children.len < 2) continue;
                const key_val = prop_children[0].value orelse continue;
                if (key_val != .string) continue;
                const val = (try getNodeValue(allocator, prop_children[1])) orelse continue;
                if (obj.getPtr(key_val.string)) |existing| {
                    existing.deinit(allocator);
                    existing.* = val;
                } else {
                    const key_copy = try allocator.dupe(u8, key_val.string);
                    errdefer allocator.free(key_copy);
                    try obj.put(allocator, key_copy, val);
                }
            }
            return .{ .object = obj };
        },
        .null, .string, .number, .boolean => {
            if (node.value) |v| return try v.clone(allocator);
            return .null;
        },
        .property => return null,
    }
}

pub fn contains(node: *const Node, offset: usize, include_right_bound: bool) bool {
    return (offset >= node.offset and offset < node.offset + node.length) or
        (include_right_bound and offset == node.offset + node.length);
}

pub fn findNodeAtOffset(node: *const Node, offset: usize, include_right_bound: bool) ?*const Node {
    if (contains(node, offset, include_right_bound)) {
        if (node.children) |children| {
            for (children) |child| {
                if (child.offset > offset) break;
                if (findNodeAtOffset(child, offset, include_right_bound)) |found| {
                    return found;
                }
            }
        }
        return node;
    }
    return null;
}

pub fn visit(allocator: Allocator, text: []const u8, visitor: JSONVisitor, options: ParseOptions) !bool {
    var sc = scanner_mod.createScanner(allocator, text, false);
    defer sc.deinit();

    var json_path: std.ArrayListUnmanaged(Segment) = .empty;
    defer {
        for (json_path.items) |seg| {
            if (seg == .property) allocator.free(seg.property);
        }
        json_path.deinit(allocator);
    }

    const Parser = struct {
        allocator: Allocator,
        sc: *scanner_mod.JSONScanner,
        visitor: JSONVisitor,
        options: ParseOptions,
        json_path: *std.ArrayListUnmanaged(Segment),
        suppressed_callbacks: usize = 0,

        fn emitComment(self: *@This()) !void {
            if (self.suppressed_callbacks == 0) {
                if (self.visitor.onComment) |cb| {
                    try cb(self.visitor.context, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        fn emitError(self: *@This(), code: ParseErrorCode) !void {
            if (self.suppressed_callbacks == 0) {
                if (self.visitor.onError) |cb| {
                    try cb(self.visitor.context, code, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        fn emitSeparator(self: *@This(), sep: u8) !void {
            if (self.suppressed_callbacks == 0) {
                if (self.visitor.onSeparator) |cb| {
                    try cb(self.visitor.context, sep, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        fn emitObjectBegin(self: *@This()) !void {
            if (self.visitor.onObjectBegin) |cb| {
                if (self.suppressed_callbacks > 0) {
                    self.suppressed_callbacks += 1;
                } else {
                    const cont = try cb(self.visitor.context, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.json_path.items);
                    if (!cont) self.suppressed_callbacks = 1;
                }
            }
        }

        fn emitObjectEnd(self: *@This()) !void {
            if (self.visitor.onObjectEnd) |cb| {
                if (self.suppressed_callbacks > 0) self.suppressed_callbacks -= 1;
                if (self.suppressed_callbacks == 0) {
                    try cb(self.visitor.context, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        fn emitArrayBegin(self: *@This()) !void {
            if (self.visitor.onArrayBegin) |cb| {
                if (self.suppressed_callbacks > 0) {
                    self.suppressed_callbacks += 1;
                } else {
                    const cont = try cb(self.visitor.context, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.json_path.items);
                    if (!cont) self.suppressed_callbacks = 1;
                }
            }
        }

        fn emitArrayEnd(self: *@This()) !void {
            if (self.visitor.onArrayEnd) |cb| {
                if (self.suppressed_callbacks > 0) self.suppressed_callbacks -= 1;
                if (self.suppressed_callbacks == 0) {
                    try cb(self.visitor.context, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        fn emitObjectProperty(self: *@This(), prop: []const u8) !void {
            if (self.suppressed_callbacks == 0) {
                if (self.visitor.onObjectProperty) |cb| {
                    try cb(self.visitor.context, prop, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.json_path.items);
                }
            }
        }

        fn emitLiteralValue(self: *@This(), val: JsonValue) !void {
            if (self.suppressed_callbacks == 0) {
                if (self.visitor.onLiteralValue) |cb| {
                    try cb(self.visitor.context, val, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.json_path.items);
                }
            }
        }

        fn scanNext(self: *@This()) !SyntaxKind {
            while (true) {
                const token = self.sc.scan();
                switch (self.sc.getTokenError()) {
                    .InvalidUnicode => try self.handleError(.InvalidUnicode, &.{}, &.{}),
                    .InvalidEscapeCharacter => try self.handleError(.InvalidEscapeCharacter, &.{}, &.{}),
                    .UnexpectedEndOfNumber => try self.handleError(.UnexpectedEndOfNumber, &.{}, &.{}),
                    .UnexpectedEndOfComment => {
                        if (!self.options.disallow_comments) {
                            try self.handleError(.UnexpectedEndOfComment, &.{}, &.{});
                        }
                    },
                    .UnexpectedEndOfString => try self.handleError(.UnexpectedEndOfString, &.{}, &.{}),
                    .InvalidCharacter => try self.handleError(.InvalidCharacter, &.{}, &.{}),
                    .None => {},
                }
                switch (token) {
                    .LineCommentTrivia, .BlockCommentTrivia => {
                        if (self.options.disallow_comments) {
                            try self.handleError(.InvalidCommentToken, &.{}, &.{});
                        } else {
                            try self.emitComment();
                        }
                    },
                    .Unknown => try self.handleError(.InvalidSymbol, &.{}, &.{}),
                    .Trivia, .LineBreakTrivia => {},
                    else => return token,
                }
            }
        }

        fn handleError(self: *@This(), code: ParseErrorCode, skip_until_after: []const SyntaxKind, skip_until: []const SyntaxKind) anyerror!void {
            try self.emitError(code);
            if (skip_until_after.len + skip_until.len > 0) {
                var token = self.sc.getToken();
                while (token != .EOF) {
                    if (std.mem.indexOfScalar(SyntaxKind, skip_until_after, token) != null) {
                        _ = try self.scanNext();
                        break;
                    } else if (std.mem.indexOfScalar(SyntaxKind, skip_until, token) != null) {
                        break;
                    }
                    token = try self.scanNext();
                }
            }
        }

        fn parseString(self: *@This(), is_value: bool) !bool {
            const value = self.sc.getTokenValue();
            if (is_value) {
                try self.emitLiteralValue(.{ .string = value });
            } else {
                try self.emitObjectProperty(value);
                try self.json_path.append(self.allocator, .{ .property = try self.allocator.dupe(u8, value) });
            }
            _ = try self.scanNext();
            return true;
        }

        fn parseLiteral(self: *@This()) !bool {
            switch (self.sc.getToken()) {
                .NumericLiteral => {
                    const token_value = self.sc.getTokenValue();
                    var val: f64 = std.fmt.parseFloat(f64, token_value) catch std.math.nan(f64);
                    if (std.math.isNan(val)) {
                        try self.handleError(.InvalidNumberFormat, &.{}, &.{});
                        val = 0;
                    }
                    try self.emitLiteralValue(.{ .number = val });
                },
                .NullKeyword => try self.emitLiteralValue(.null),
                .TrueKeyword => try self.emitLiteralValue(.{ .bool = true }),
                .FalseKeyword => try self.emitLiteralValue(.{ .bool = false }),
                else => return false,
            }
            _ = try self.scanNext();
            return true;
        }

        fn parseProperty(self: *@This()) anyerror!bool {
            if (self.sc.getToken() != .StringLiteral) {
                try self.handleError(.PropertyNameExpected, &.{}, &.{ .CloseBraceToken, .CommaToken });
                return false;
            }
            _ = try self.parseString(false);
            if (self.sc.getToken() == .ColonToken) {
                try self.emitSeparator(':');
                _ = try self.scanNext();
                if (!try self.parseValue()) {
                    try self.handleError(.ValueExpected, &.{}, &.{ .CloseBraceToken, .CommaToken });
                }
            } else {
                try self.handleError(.ColonExpected, &.{}, &.{ .CloseBraceToken, .CommaToken });
            }
            if (self.json_path.pop()) |seg| {
                if (seg == .property) self.allocator.free(seg.property);
            }
            return true;
        }

        fn parseObject(self: *@This()) anyerror!bool {
            try self.emitObjectBegin();
            _ = try self.scanNext();

            var needs_comma = false;
            while (self.sc.getToken() != .CloseBraceToken and self.sc.getToken() != .EOF) {
                if (self.sc.getToken() == .CommaToken) {
                    if (!needs_comma) {
                        try self.handleError(.ValueExpected, &.{}, &.{});
                    }
                    try self.emitSeparator(',');
                    _ = try self.scanNext();
                    if (self.sc.getToken() == .CloseBraceToken and self.options.allow_trailing_comma) {
                        break;
                    }
                } else if (needs_comma) {
                    try self.handleError(.CommaExpected, &.{}, &.{});
                }
                if (!try self.parseProperty()) {
                    try self.handleError(.ValueExpected, &.{}, &.{ .CloseBraceToken, .CommaToken });
                }
                needs_comma = true;
            }
            try self.emitObjectEnd();
            if (self.sc.getToken() != .CloseBraceToken) {
                try self.handleError(.CloseBraceExpected, &.{.CloseBraceToken}, &.{});
            } else {
                _ = try self.scanNext();
            }
            return true;
        }

        fn parseArray(self: *@This()) anyerror!bool {
            try self.emitArrayBegin();
            _ = try self.scanNext();
            var is_first_element = true;
            var needs_comma = false;

            while (self.sc.getToken() != .CloseBracketToken and self.sc.getToken() != .EOF) {
                if (self.sc.getToken() == .CommaToken) {
                    if (!needs_comma) {
                        try self.handleError(.ValueExpected, &.{}, &.{});
                    }
                    try self.emitSeparator(',');
                    _ = try self.scanNext();
                    if (self.sc.getToken() == .CloseBracketToken and self.options.allow_trailing_comma) {
                        break;
                    }
                } else if (needs_comma) {
                    try self.handleError(.CommaExpected, &.{}, &.{});
                }
                if (is_first_element) {
                    try self.json_path.append(self.allocator, .{ .index = 0 });
                    is_first_element = false;
                } else {
                    self.json_path.items[self.json_path.items.len - 1].index += 1;
                }
                if (!try self.parseValue()) {
                    try self.handleError(.ValueExpected, &.{}, &.{ .CloseBracketToken, .CommaToken });
                }
                needs_comma = true;
            }
            try self.emitArrayEnd();
            if (!is_first_element) {
                _ = self.json_path.pop();
            }
            if (self.sc.getToken() != .CloseBracketToken) {
                try self.handleError(.CloseBracketExpected, &.{.CloseBracketToken}, &.{});
            } else {
                _ = try self.scanNext();
            }
            return true;
        }

        fn parseValue(self: *@This()) anyerror!bool {
            return switch (self.sc.getToken()) {
                .OpenBracketToken => self.parseArray(),
                .OpenBraceToken => self.parseObject(),
                .StringLiteral => self.parseString(true),
                else => self.parseLiteral(),
            };
        }
    };

    var p = Parser{
        .allocator = allocator,
        .sc = &sc,
        .visitor = visitor,
        .options = options,
        .json_path = &json_path,
    };

    _ = try p.scanNext();
    if (sc.getToken() == .EOF) {
        if (options.allow_empty_content) {
            return true;
        }
        try p.handleError(.ValueExpected, &.{}, &.{});
        return false;
    }
    if (!try p.parseValue()) {
        try p.handleError(.ValueExpected, &.{}, &.{});
        return false;
    }
    if (sc.getToken() != .EOF) {
        try p.handleError(.EndOfFileExpected, &.{}, &.{});
    }
    return true;
}

pub fn stripComments(allocator: Allocator, text: []const u8, replace_ch: ?[]const u8) ![]u8 {
    var sc = scanner_mod.createScanner(allocator, text, false);
    defer sc.deinit();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var offset: usize = 0;
    while (true) {
        const pos = sc.getPosition();
        const kind = sc.scan();
        switch (kind) {
            .LineCommentTrivia, .BlockCommentTrivia, .EOF => {
                if (offset != pos) {
                    try out.appendSlice(allocator, text[offset..pos]);
                }
                if (replace_ch) |rep| {
                    const tok_val = sc.getTokenValue();
                    for (tok_val) |byte| {
                        if (byte == '\r' or byte == '\n') {
                            try out.append(allocator, byte);
                        } else {
                            try out.appendSlice(allocator, rep);
                        }
                    }
                }
                offset = sc.getPosition();
                if (kind == .EOF) break;
            },
            else => {},
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn getNodeType(value: JsonValue) NodeType {
    return switch (value) {
        .bool => .boolean,
        .number => .number,
        .string => .string,
        .null => .null,
        .array => .array,
        .object => .object,
    };
}
