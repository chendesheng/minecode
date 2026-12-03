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

pub fn parseJsonNumber(token_value: []const u8) ?f64 {
    if (token_value.len == 0) return null;
    var i: usize = 0;
    const neg = token_value[0] == '-';
    if (neg) i = 1;
    const digits = token_value.len - i;
    if (digits >= 1 and digits <= 15) {
        var acc: u64 = 0;
        var all_digits = true;
        for (token_value[i..]) |c| {
            if (c < '0' or c > '9') {
                all_digits = false;
                break;
            }
            acc = acc * 10 + (c - '0');
        }
        if (all_digits) {
            const f: f64 = @floatFromInt(acc);
            return if (neg) -f else f;
        }
    }
    const val = std.fmt.parseFloat(f64, token_value) catch return null;
    if (std.math.isNan(val)) return null;
    return val;
}

pub fn parse(allocator: Allocator, text: []const u8, errors: ?*std.ArrayListUnmanaged(ParseError), options: ParseOptions) !?JsonValue {
    const Frame = union(enum) {
        array: usize,
        object: std.StringArrayHashMapUnmanaged(JsonValue),
    };

    const ParseState = struct {
        allocator: Allocator,
        errors: ?*std.ArrayListUnmanaged(ParseError),
        current_property: ?[]u8 = null,
        frames: std.ArrayListUnmanaged(Frame) = .empty,
        pending_keys: std.ArrayListUnmanaged(?[]u8) = .empty,
        value_stack: std.ArrayListUnmanaged(JsonValue) = .empty,

        fn deinit(self: *@This()) void {
            if (self.current_property) |p| self.allocator.free(p);
            for (self.pending_keys.items) |pk| {
                if (pk) |k| self.allocator.free(k);
            }
            self.pending_keys.deinit(self.allocator);
            for (self.value_stack.items) |*item| item.deinit(self.allocator);
            self.value_stack.deinit(self.allocator);
            for (self.frames.items) |*frame| {
                switch (frame.*) {
                    .array => {},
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
                .array => {
                    if (key) |k| self.allocator.free(k);
                    try self.value_stack.append(self.allocator, val);
                },
                .object => |*obj| {
                    if (key) |prop| {
                        const gop = blk: {
                            errdefer self.allocator.free(prop);
                            break :blk try obj.getOrPut(self.allocator, prop);
                        };
                        if (gop.found_existing) {
                            gop.value_ptr.deinit(self.allocator);
                            gop.value_ptr.* = val;
                            self.allocator.free(prop);
                        } else {
                            gop.value_ptr.* = val;
                        }
                    } else {
                        val.deinit(self.allocator);
                    }
                },
            }
        }

        pub fn onObjectBegin(self: *@This(), _: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            const key = self.current_property;
            self.current_property = null;
            errdefer if (key) |k| self.allocator.free(k);
            try self.pending_keys.append(self.allocator, key);
            try self.frames.append(self.allocator, .{ .object = .empty });
        }

        pub fn onObjectProperty(self: *@This(), name: []const u8, _: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            if (self.current_property) |old| self.allocator.free(old);
            self.current_property = try self.allocator.dupe(u8, name);
        }

        pub fn onObjectEnd(self: *@This(), _: usize, _: usize, _: usize, _: usize) anyerror!void {
            if (self.current_property) |old| {
                self.allocator.free(old);
                self.current_property = null;
            }
            const frame = self.frames.pop().?;
            const key = self.pending_keys.pop().?;
            try self.attachToParent(self.frames.items.len - 1, key, .{ .object = frame.object });
        }

        pub fn onArrayBegin(self: *@This(), _: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            const key = self.current_property;
            self.current_property = null;
            errdefer if (key) |k| self.allocator.free(k);
            try self.pending_keys.append(self.allocator, key);
            try self.frames.append(self.allocator, .{ .array = self.value_stack.items.len });
        }

        pub fn onArrayEnd(self: *@This(), _: usize, _: usize, _: usize, _: usize) anyerror!void {
            if (self.current_property) |old| {
                self.allocator.free(old);
                self.current_property = null;
            }
            const frame = self.frames.pop().?;
            const key = self.pending_keys.pop().?;
            const start = frame.array;
            const slice = self.value_stack.items[start..];
            const items: []JsonValue = blk: {
                errdefer if (key) |k| self.allocator.free(k);
                break :blk if (slice.len > 0) try self.allocator.dupe(JsonValue, slice) else &.{};
            };
            self.value_stack.shrinkRetainingCapacity(start);
            try self.attachToParent(self.frames.items.len - 1, key, .{ .array = items });
        }

        pub fn onLiteralValue(self: *@This(), val: JsonValue, _: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            const key = self.current_property;
            self.current_property = null;
            errdefer if (key) |k| self.allocator.free(k);
            const cloned: JsonValue = switch (val) {
                .null => .null,
                .bool => |b| .{ .bool = b },
                .number => |n| .{ .number = n },
                .string => |s| .{ .string = try self.allocator.dupe(u8, s) },
                else => try val.clone(self.allocator),
            };
            try self.attachToParent(self.frames.items.len - 1, key, cloned);
        }

        pub fn onError(self: *@This(), err_code: ParseErrorCode, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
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
    try state.frames.append(allocator, .{ .array = 0 });

    _ = try visitWith(allocator, text, &state, options, false);

    if (state.value_stack.items.len == 0) return null;
    const result = state.value_stack.items[0];
    // Move ownership out of value_stack[0]
    state.value_stack.items[0] = .null;
    return result;
}

pub fn parseTree(allocator: Allocator, text: []const u8, errors: ?*std.ArrayListUnmanaged(ParseError), options: ParseOptions) !?*Node {
    const ContainerFrame = struct {
        node: *Node,
        child_start: usize,
    };

    const State = struct {
        allocator: Allocator,
        errors: ?*std.ArrayListUnmanaged(ParseError),
        frames: std.ArrayListUnmanaged(ContainerFrame) = .empty,
        child_stack: std.ArrayListUnmanaged(*Node) = .empty,

        fn deinitOnError(self: *@This()) void {
            // Finalize any still-open frames so root_node.deinit cleans up every created Node.
            var i = self.frames.items.len;
            while (i > 0) {
                i -= 1;
                const frame = self.frames.items[i];
                const children = self.child_stack.items[frame.child_start..];
                for (children) |child| child.deinit(self.allocator);
                self.child_stack.shrinkRetainingCapacity(frame.child_start);
                if (i == 0) {
                    if (frame.node.children) |ch| {
                        if (ch.len > 0) self.allocator.free(ch);
                    }
                    self.allocator.destroy(frame.node);
                }
            }
            self.frames.deinit(self.allocator);
            self.child_stack.deinit(self.allocator);
        }

        fn currentNode(self: *const @This()) *Node {
            return self.frames.items[self.frames.items.len - 1].node;
        }

        fn pushLeaf(self: *@This(), node_data: Node) !*Node {
            const node = try self.allocator.create(Node);
            errdefer self.allocator.destroy(node);
            node.* = node_data;
            try self.child_stack.append(self.allocator, node);
            return node;
        }

        fn pushContainer(self: *@This(), node_data: Node) !void {
            const node = try self.allocator.create(Node);
            errdefer self.allocator.destroy(node);
            node.* = node_data;
            try self.child_stack.append(self.allocator, node);
            try self.frames.append(self.allocator, .{
                .node = node,
                .child_start = self.child_stack.items.len,
            });
        }

        fn popContainer(self: *@This()) !void {
            const frame = self.frames.pop().?;
            const children = self.child_stack.items[frame.child_start..];
            if (children.len > 0) {
                frame.node.children = try self.allocator.dupe(*Node, children);
            } else {
                frame.node.children = &.{};
            }
            self.child_stack.shrinkRetainingCapacity(frame.child_start);
        }

        fn ensurePropertyComplete(self: *@This(), end_offset: usize) !void {
            if (self.currentNode().type == .property) {
                self.currentNode().length = end_offset - self.currentNode().offset;
                try self.popContainer();
            }
        }

        pub fn onObjectBegin(self: *@This(), offset: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            try self.pushContainer(.{
                .type = .object,
                .offset = offset,
                .length = 0,
                .parent = self.currentNode(),
                .children = &.{},
            });
        }

        pub fn onObjectProperty(self: *@This(), name: []const u8, offset: usize, length: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            try self.pushContainer(.{
                .type = .property,
                .offset = offset,
                .length = 0,
                .parent = self.currentNode(),
                .children = &.{},
            });
            const dup_name = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(dup_name);
            _ = try self.pushLeaf(.{
                .type = .string,
                .value = .{ .string = dup_name },
                .offset = offset,
                .length = length,
                .parent = self.currentNode(),
            });
        }

        pub fn onObjectEnd(self: *@This(), offset: usize, length: usize, _: usize, _: usize) anyerror!void {
            try self.ensurePropertyComplete(offset + length);
            self.currentNode().length = offset + length - self.currentNode().offset;
            try self.popContainer();
            try self.ensurePropertyComplete(offset + length);
        }

        pub fn onArrayBegin(self: *@This(), offset: usize, _: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            try self.pushContainer(.{
                .type = .array,
                .offset = offset,
                .length = 0,
                .parent = self.currentNode(),
                .children = &.{},
            });
        }

        pub fn onArrayEnd(self: *@This(), offset: usize, length: usize, _: usize, _: usize) anyerror!void {
            self.currentNode().length = offset + length - self.currentNode().offset;
            try self.popContainer();
            try self.ensurePropertyComplete(offset + length);
        }

        pub fn onLiteralValue(self: *@This(), val: JsonValue, offset: usize, length: usize, _: usize, _: usize, _: []const Segment) anyerror!void {
            var cloned: JsonValue = switch (val) {
                .null => .null,
                .bool => |b| .{ .bool = b },
                .number => |n| .{ .number = n },
                .string => |s| .{ .string = try self.allocator.dupe(u8, s) },
                else => try val.clone(self.allocator),
            };
            errdefer cloned.deinit(self.allocator);
            _ = try self.pushLeaf(.{
                .type = getNodeType(cloned),
                .value = cloned,
                .offset = offset,
                .length = length,
                .parent = self.currentNode(),
            });
            try self.ensurePropertyComplete(offset + length);
        }

        pub fn onSeparator(self: *@This(), sep: u8, offset: usize, _: usize, _: usize, _: usize) anyerror!void {
            if (self.currentNode().type == .property) {
                if (sep == ':') {
                    self.currentNode().colon_offset = offset;
                } else if (sep == ',') {
                    try self.ensurePropertyComplete(offset);
                }
            }
        }

        pub fn onError(self: *@This(), err_code: ParseErrorCode, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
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

    var state = State{
        .allocator = allocator,
        .errors = errors,
    };
    errdefer state.deinitOnError();
    try state.frames.append(allocator, .{ .node = root_node, .child_start = 0 });

    _ = try visitWith(allocator, text, &state, options, false);

    // Finalize any unclosed frames (on malformed JSON) back down to the artificial root.
    while (state.frames.items.len > 1) {
        try state.popContainer();
    }

    const root_children = state.child_stack.items;
    const result: ?*Node = if (root_children.len > 0) root_children[0] else null;
    if (result) |r| {
        r.parent = null;
        for (root_children[1..]) |extra| extra.deinit(allocator);
    }
    allocator.destroy(root_node);
    state.frames.deinit(allocator);
    state.child_stack.deinit(allocator);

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
    const DynamicAdapter = struct {
        v: JSONVisitor,

        pub fn onObjectBegin(self: *@This(), offset: usize, length: usize, start_line: usize, start_character: usize, path: []const Segment) anyerror!bool {
            if (self.v.onObjectBegin) |cb| {
                return cb(self.v.context, offset, length, start_line, start_character, path);
            }
            return true;
        }
        pub fn onObjectProperty(self: *@This(), name: []const u8, offset: usize, length: usize, start_line: usize, start_character: usize, path: []const Segment) anyerror!void {
            if (self.v.onObjectProperty) |cb| {
                try cb(self.v.context, name, offset, length, start_line, start_character, path);
            }
        }
        pub fn onObjectEnd(self: *@This(), offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
            if (self.v.onObjectEnd) |cb| {
                try cb(self.v.context, offset, length, start_line, start_character);
            }
        }
        pub fn onArrayBegin(self: *@This(), offset: usize, length: usize, start_line: usize, start_character: usize, path: []const Segment) anyerror!bool {
            if (self.v.onArrayBegin) |cb| {
                return cb(self.v.context, offset, length, start_line, start_character, path);
            }
            return true;
        }
        pub fn onArrayEnd(self: *@This(), offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
            if (self.v.onArrayEnd) |cb| {
                try cb(self.v.context, offset, length, start_line, start_character);
            }
        }
        pub fn onLiteralValue(self: *@This(), val: JsonValue, offset: usize, length: usize, start_line: usize, start_character: usize, path: []const Segment) anyerror!void {
            if (self.v.onLiteralValue) |cb| {
                try cb(self.v.context, val, offset, length, start_line, start_character, path);
            }
        }
        pub fn onSeparator(self: *@This(), sep: u8, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
            if (self.v.onSeparator) |cb| {
                try cb(self.v.context, sep, offset, length, start_line, start_character);
            }
        }
        pub fn onComment(self: *@This(), offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
            if (self.v.onComment) |cb| {
                try cb(self.v.context, offset, length, start_line, start_character);
            }
        }
        pub fn onError(self: *@This(), code: ParseErrorCode, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void {
            if (self.v.onError) |cb| {
                try cb(self.v.context, code, offset, length, start_line, start_character);
            }
        }
    };

    var adapter = DynamicAdapter{ .v = visitor };
    return visitWith(allocator, text, &adapter, options, true);
}

fn callbackReturnsBool(comptime V: type, comptime name: []const u8) bool {
    if (!@hasDecl(V, name)) return false;
    const fn_info = @typeInfo(@TypeOf(@field(V, name))).@"fn";
    const ret = fn_info.return_type orelse return false;
    return switch (@typeInfo(ret)) {
        .error_union => |eu| eu.payload == bool,
        .bool => true,
        else => false,
    };
}

/// Comptime-specialized visitor driver. Avoids indirect function calls, unused
/// callback dispatch, and `json_path` tracking when `track_path == false`.
pub fn visitWith(
    allocator: Allocator,
    text: []const u8,
    visitor: anytype,
    options: ParseOptions,
    comptime track_path: bool,
) !bool {
    const V = @typeInfo(@TypeOf(visitor)).pointer.child;
    const obj_can_suppress = comptime callbackReturnsBool(V, "onObjectBegin");
    const arr_can_suppress = comptime callbackReturnsBool(V, "onArrayBegin");
    const can_suppress = comptime (obj_can_suppress or arr_can_suppress);

    var sc = scanner_mod.createScanner(allocator, text, false);
    defer sc.deinit();

    var json_path: std.ArrayListUnmanaged(Segment) = .empty;
    var path_owned: std.ArrayListUnmanaged(bool) = .empty;
    defer if (track_path) {
        for (json_path.items, path_owned.items) |seg, owned| {
            if (owned and seg == .property) allocator.free(seg.property);
        }
        json_path.deinit(allocator);
        path_owned.deinit(allocator);
    };

    const Parser = struct {
        allocator: Allocator,
        sc: *scanner_mod.JSONScanner,
        visitor: *V,
        options: ParseOptions,
        json_path: *std.ArrayListUnmanaged(Segment),
        path_owned: *std.ArrayListUnmanaged(bool),
        suppressed_callbacks: usize = 0,

        inline fn currentPath(self: *const @This()) []const Segment {
            return if (track_path) self.json_path.items else &.{};
        }

        inline fn emitComment(self: *@This()) !void {
            if (comptime @hasDecl(V, "onComment")) {
                if (!can_suppress or self.suppressed_callbacks == 0) {
                    try self.visitor.onComment(self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        inline fn emitError(self: *@This(), code: ParseErrorCode) !void {
            if (comptime @hasDecl(V, "onError")) {
                if (!can_suppress or self.suppressed_callbacks == 0) {
                    try self.visitor.onError(code, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        inline fn emitSeparator(self: *@This(), sep: u8) !void {
            if (comptime @hasDecl(V, "onSeparator")) {
                if (!can_suppress or self.suppressed_callbacks == 0) {
                    try self.visitor.onSeparator(sep, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        inline fn emitObjectBegin(self: *@This()) !void {
            if (comptime @hasDecl(V, "onObjectBegin")) {
                if (can_suppress and self.suppressed_callbacks > 0) {
                    self.suppressed_callbacks += 1;
                } else if (comptime obj_can_suppress) {
                    const cont = try self.visitor.onObjectBegin(self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.currentPath());
                    if (!cont) self.suppressed_callbacks = 1;
                } else {
                    try self.visitor.onObjectBegin(self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.currentPath());
                }
            }
        }

        inline fn emitObjectEnd(self: *@This()) !void {
            if (comptime @hasDecl(V, "onObjectEnd")) {
                if (can_suppress and self.suppressed_callbacks > 0) self.suppressed_callbacks -= 1;
                if (!can_suppress or self.suppressed_callbacks == 0) {
                    try self.visitor.onObjectEnd(self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        inline fn emitArrayBegin(self: *@This()) !void {
            if (comptime @hasDecl(V, "onArrayBegin")) {
                if (can_suppress and self.suppressed_callbacks > 0) {
                    self.suppressed_callbacks += 1;
                } else if (comptime arr_can_suppress) {
                    const cont = try self.visitor.onArrayBegin(self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.currentPath());
                    if (!cont) self.suppressed_callbacks = 1;
                } else {
                    try self.visitor.onArrayBegin(self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.currentPath());
                }
            }
        }

        inline fn emitArrayEnd(self: *@This()) !void {
            if (comptime @hasDecl(V, "onArrayEnd")) {
                if (can_suppress and self.suppressed_callbacks > 0) self.suppressed_callbacks -= 1;
                if (!can_suppress or self.suppressed_callbacks == 0) {
                    try self.visitor.onArrayEnd(self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter());
                }
            }
        }

        inline fn emitObjectProperty(self: *@This(), prop: []const u8) !void {
            if (comptime @hasDecl(V, "onObjectProperty")) {
                if (!can_suppress or self.suppressed_callbacks == 0) {
                    try self.visitor.onObjectProperty(prop, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.currentPath());
                }
            }
        }

        inline fn emitLiteralValue(self: *@This(), val: JsonValue) !void {
            if (comptime @hasDecl(V, "onLiteralValue")) {
                if (!can_suppress or self.suppressed_callbacks == 0) {
                    try self.visitor.onLiteralValue(val, self.sc.getTokenOffset(), self.sc.getTokenLength(), self.sc.getTokenStartLine(), self.sc.getTokenStartCharacter(), self.currentPath());
                }
            }
        }

        fn scanNext(self: *@This()) !SyntaxKind {
            while (true) {
                const token = self.sc.scanSkipWhitespace();
                if (self.sc.getTokenError() != .None) {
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
                if (track_path) {
                    if (self.sc.isTokenValueBorrowed()) {
                        try self.json_path.append(self.allocator, .{ .property = value });
                        try self.path_owned.append(self.allocator, false);
                    } else {
                        const owned_copy = try self.allocator.dupe(u8, value);
                        errdefer self.allocator.free(owned_copy);
                        try self.json_path.append(self.allocator, .{ .property = owned_copy });
                        try self.path_owned.append(self.allocator, true);
                    }
                }
            }
            _ = try self.scanNext();
            return true;
        }

        fn parseLiteral(self: *@This()) !bool {
            switch (self.sc.getToken()) {
                .NumericLiteral => {
                    const token_value = self.sc.getTokenValue();
                    var val: f64 = parseJsonNumber(token_value) orelse blk: {
                        try self.handleError(.InvalidNumberFormat, &.{}, &.{});
                        break :blk 0;
                    };
                    _ = &val;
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
            if (track_path) {
                if (self.json_path.pop()) |seg| {
                    const owned = self.path_owned.pop() orelse false;
                    if (owned and seg == .property) self.allocator.free(seg.property);
                }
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
                if (track_path) {
                    if (is_first_element) {
                        try self.json_path.append(self.allocator, .{ .index = 0 });
                        try self.path_owned.append(self.allocator, false);
                        is_first_element = false;
                    } else {
                        self.json_path.items[self.json_path.items.len - 1].index += 1;
                    }
                }
                if (!try self.parseValue()) {
                    try self.handleError(.ValueExpected, &.{}, &.{ .CloseBracketToken, .CommaToken });
                }
                needs_comma = true;
            }
            try self.emitArrayEnd();
            if (track_path) {
                if (!is_first_element) {
                    _ = self.json_path.pop();
                    _ = self.path_owned.pop();
                }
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
        .path_owned = &path_owned,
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
    if (std.mem.indexOfScalar(u8, text, '/') == null) {
        return allocator.dupe(u8, text);
    }
    var sc = scanner_mod.createScanner(allocator, text, false);
    defer sc.deinit();

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len);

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
