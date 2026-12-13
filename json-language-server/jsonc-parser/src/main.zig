// Port of `node-jsonc-parser/src/main.ts`.
//
// Native UTF-8 port: all offsets, lengths, and character columns are 0-based
// UTF-8 byte counts.

const std = @import("std");
const support_sort = @import("language_support").sort;
const Allocator = std.mem.Allocator;

pub const scanner = @import("impl/scanner.zig");
pub const parser = @import("impl/parser.zig");
pub const formatter = @import("impl/format.zig");
pub const edit = @import("impl/edit.zig");
pub const string_intern = @import("stringIntern.zig");

pub const JSONScanner = scanner.JSONScanner;
pub const createScanner = scanner.createScanner;
pub const EditError = edit.EditError;

pub const ScanError = enum(u8) {
    None = 0,
    UnexpectedEndOfComment = 1,
    UnexpectedEndOfString = 2,
    UnexpectedEndOfNumber = 3,
    InvalidUnicode = 4,
    InvalidEscapeCharacter = 5,
    InvalidCharacter = 6,
};

pub const SyntaxKind = enum(u8) {
    OpenBraceToken = 1,
    CloseBraceToken = 2,
    OpenBracketToken = 3,
    CloseBracketToken = 4,
    CommaToken = 5,
    ColonToken = 6,
    NullKeyword = 7,
    TrueKeyword = 8,
    FalseKeyword = 9,
    StringLiteral = 10,
    NumericLiteral = 11,
    LineCommentTrivia = 12,
    BlockCommentTrivia = 13,
    LineBreakTrivia = 14,
    Trivia = 15,
    Unknown = 16,
    EOF = 17,
};

pub const ParseError = struct {
    @"error": ParseErrorCode,
    offset: usize,
    length: usize,
    start_line: usize = 0,
    start_character: usize = 0,
};

pub const ParseErrorCode = enum(u8) {
    InvalidSymbol = 1,
    InvalidNumberFormat = 2,
    PropertyNameExpected = 3,
    ValueExpected = 4,
    ColonExpected = 5,
    CommaExpected = 6,
    CloseBraceExpected = 7,
    CloseBracketExpected = 8,
    EndOfFileExpected = 9,
    InvalidCommentToken = 10,
    UnexpectedEndOfComment = 11,
    UnexpectedEndOfString = 12,
    UnexpectedEndOfNumber = 13,
    InvalidUnicode = 14,
    InvalidEscapeCharacter = 15,
    InvalidCharacter = 16,
};

pub fn printParseErrorCode(code: ParseErrorCode) []const u8 {
    return @tagName(code);
}

pub const NodeType = enum {
    object,
    array,
    property,
    string,
    number,
    boolean,
    null,
};

pub const JsonValue = union(enum) {
    null,
    bool: bool,
    number: f64,
    string: []const u8,
    array: []JsonValue,
    object: std.StringArrayHashMapUnmanaged(JsonValue),

    pub fn clone(self: JsonValue, allocator: Allocator) Allocator.Error!JsonValue {
        return switch (self) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .number => |n| .{ .number = n },
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            .array => |arr| blk: {
                const copy = try allocator.alloc(JsonValue, arr.len);
                var built: usize = 0;
                errdefer {
                    for (copy[0..built]) |*item| item.deinit(allocator);
                    allocator.free(copy);
                }
                for (arr, 0..) |item, i| {
                    copy[i] = try item.clone(allocator);
                    built = i + 1;
                }
                break :blk .{ .array = copy };
            },
            .object => |obj| blk: {
                var copy: std.StringArrayHashMapUnmanaged(JsonValue) = .empty;
                errdefer {
                    var it = copy.iterator();
                    while (it.next()) |e| {
                        allocator.free(e.key_ptr.*);
                        e.value_ptr.deinit(allocator);
                    }
                    copy.deinit(allocator);
                }
                var it = obj.iterator();
                while (it.next()) |entry| {
                    const k = try allocator.dupe(u8, entry.key_ptr.*);
                    errdefer allocator.free(k);
                    var v = try entry.value_ptr.clone(allocator);
                    errdefer v.deinit(allocator);
                    try copy.put(allocator, k, v);
                }
                break :blk .{ .object = copy };
            },
        };
    }

    pub fn deinit(self: *JsonValue, allocator: Allocator) void {
        switch (self.*) {
            .null, .bool, .number => {},
            .string => |s| allocator.free(s),
            .array => |arr| {
                for (arr) |*item| item.deinit(allocator);
                allocator.free(arr);
            },
            .object => |*obj| {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    entry.value_ptr.deinit(allocator);
                }
                obj.deinit(allocator);
            },
        }
        self.* = .null;
    }

    pub fn eql(a: JsonValue, b: JsonValue) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .bool => |v| v == b.bool,
            .number => |v| v == b.number,
            .string => |v| std.mem.eql(u8, v, b.string),
            .array => |arr| blk: {
                if (arr.len != b.array.len) break :blk false;
                for (arr, b.array) |x, y| {
                    if (!x.eql(y)) break :blk false;
                }
                break :blk true;
            },
            .object => |obj| blk: {
                if (obj.count() != b.object.count()) break :blk false;
                var it = obj.iterator();
                while (it.next()) |entry| {
                    const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                    if (!entry.value_ptr.eql(other)) break :blk false;
                }
                break :blk true;
            },
        };
    }
};

pub const Node = struct {
    type: NodeType,
    value: ?JsonValue = null,
    offset: usize,
    length: usize,
    colon_offset: ?usize = null,
    parent: ?*Node = null,
    children: ?[]*Node = null,

    pub fn deinit(self: *Node, allocator: Allocator) void {
        if (self.value) |*v| v.deinit(allocator);
        if (self.children) |children| {
            for (children) |child| child.deinit(allocator);
            if (children.len > 0) allocator.free(children);
        }
        allocator.destroy(self);
    }
};

pub const Segment = union(enum) {
    property: []const u8,
    index: isize,

    pub fn eql(a: Segment, b: Segment) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .property => |s| std.mem.eql(u8, s, b.property),
            .index => |i| i == b.index,
        };
    }
};

pub const JSONPath = []const Segment;

pub const Location = struct {
    previous_node: ?*Node = null,
    path: []Segment,
    is_at_property_key: bool,

    pub fn deinit(self: *Location, allocator: Allocator) void {
        for (self.path) |seg| {
            if (seg == .property) allocator.free(seg.property);
        }
        allocator.free(self.path);
        if (self.previous_node) |prev| prev.deinit(allocator);
        self.* = undefined;
    }

    pub fn matches(self: *const Location, pattern: []const Segment) bool {
        var k: usize = 0;
        var i: usize = 0;
        while (k < pattern.len and i < self.path.len) : (i += 1) {
            if (pattern[k].eql(self.path[i]) or (pattern[k] == .property and std.mem.eql(u8, pattern[k].property, "*"))) {
                k += 1;
            } else if (!(pattern[k] == .property and std.mem.eql(u8, pattern[k].property, "**"))) {
                return false;
            }
        }
        return k == pattern.len;
    }
};

pub const ParseOptions = struct {
    disallow_comments: bool = false,
    allow_trailing_comma: bool = false,
    allow_empty_content: bool = false,
};

pub const JSONVisitor = struct {
    context: *anyopaque,
    onObjectBegin: ?*const fn (ctx: *anyopaque, offset: usize, length: usize, start_line: usize, start_character: usize, path: []const Segment) anyerror!bool = null,
    onObjectProperty: ?*const fn (ctx: *anyopaque, property: []const u8, offset: usize, length: usize, start_line: usize, start_character: usize, path: []const Segment) anyerror!void = null,
    onObjectEnd: ?*const fn (ctx: *anyopaque, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void = null,
    onArrayBegin: ?*const fn (ctx: *anyopaque, offset: usize, length: usize, start_line: usize, start_character: usize, path: []const Segment) anyerror!bool = null,
    onArrayEnd: ?*const fn (ctx: *anyopaque, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void = null,
    onLiteralValue: ?*const fn (ctx: *anyopaque, value: JsonValue, offset: usize, length: usize, start_line: usize, start_character: usize, path: []const Segment) anyerror!void = null,
    onSeparator: ?*const fn (ctx: *anyopaque, character: u8, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void = null,
    onComment: ?*const fn (ctx: *anyopaque, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void = null,
    onError: ?*const fn (ctx: *anyopaque, err: ParseErrorCode, offset: usize, length: usize, start_line: usize, start_character: usize) anyerror!void = null,
};

pub const Edit = struct {
    offset: usize,
    length: usize,
    content: []const u8,
};

pub const Range = struct {
    offset: usize,
    length: usize,
};

pub const FormattingOptions = struct {
    tab_size: ?usize = null,
    insert_spaces: bool = false,
    eol: ?[]const u8 = null,
    insert_final_newline: bool = false,
    keep_lines: bool = false,
};

pub const ModificationOptions = struct {
    formatting_options: ?FormattingOptions = null,
    is_array_insertion: bool = false,
    get_insertion_index: ?*const fn (ctx: ?*anyopaque, properties: []const []const u8) usize = null,
    get_insertion_index_context: ?*anyopaque = null,
};

pub const getLocation = parser.getLocation;
pub const parse = parser.parse;
pub const parseTree = parser.parseTree;
pub const findNodeAtLocation = parser.findNodeAtLocation;
pub const findNodeAtOffset = parser.findNodeAtOffset;
pub const getNodePath = parser.getNodePath;
pub const getNodeValue = parser.getNodeValue;
pub const visit = parser.visit;
pub const visitWith = parser.visitWith;
pub const parseJsonNumber = parser.parseJsonNumber;
pub const stripComments = parser.stripComments;
pub const format = formatter.format;
pub const modify = edit.setProperty;

pub fn freeEdits(allocator: Allocator, edits: []const Edit) void {
    for (edits) |e| allocator.free(e.content);
    allocator.free(edits);
}

pub fn freePath(allocator: Allocator, path: []const Segment) void {
    for (path) |seg| {
        if (seg == .property) allocator.free(seg.property);
    }
    allocator.free(path);
}

pub fn applyEdits(allocator: Allocator, text: []const u8, edits: []const Edit) EditError![]u8 {
    const sorted = try allocator.dupe(Edit, edits);
    defer allocator.free(sorted);
    support_sort.stable(Edit, sorted, {}, struct {
        fn lessThan(_: void, a: Edit, b: Edit) bool {
            if (a.offset != b.offset) return a.offset < b.offset;
            return a.length < b.length;
        }
    }.lessThan);

    var current = try allocator.dupe(u8, text);
    errdefer allocator.free(current);
    var last_modified_offset = text.len;
    var i = sorted.len;
    while (i > 0) {
        i -= 1;
        const e = sorted[i];
        if (e.offset + e.length <= last_modified_offset) {
            const next = try edit.applyEdit(allocator, current, e);
            allocator.free(current);
            current = next;
        } else {
            return error.OverlappingEdit;
        }
        last_modified_offset = e.offset;
    }
    return current;
}

pub fn stringifyJsonValue(allocator: Allocator, value: JsonValue) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try writeJsonValue(allocator, &out, value);
    return out.toOwnedSlice(allocator);
}

pub fn writeJsonString(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) Allocator.Error!void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0C => try out.appendSlice(allocator, "\\f"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x00...0x07, 0x0B, 0x0E...0x1F => {
                var buf: [6]u8 = undefined;
                const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{ch}) catch unreachable;
                try out.appendSlice(allocator, esc);
            },
            else => try out.append(allocator, ch),
        }
    }
    try out.append(allocator, '"');
}

pub fn writeJsonValue(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), value: JsonValue) Allocator.Error!void {
    switch (value) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .number => |n| {
            if (std.math.isNan(n) or std.math.isInf(n)) {
                try out.appendSlice(allocator, "null");
            } else if (n == 0) {
                // JS JSON.stringify(-0) === "0"
                try out.append(allocator, '0');
            } else {
                var buf: [64]u8 = undefined;
                const formatted = formatJsNumber(&buf, n);
                try out.appendSlice(allocator, formatted);
            }
        },
        .string => |s| try writeJsonString(allocator, out, s),
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr, 0..) |item, i| {
                if (i > 0) try out.append(allocator, ',');
                try writeJsonValue(allocator, out, item);
            }
            try out.append(allocator, ']');
        },
        .object => |obj| {
            try out.append(allocator, '{');
            var it = obj.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try writeJsonString(allocator, out, entry.key_ptr.*);
                try out.append(allocator, ':');
                try writeJsonValue(allocator, out, entry.value_ptr.*);
            }
            try out.append(allocator, '}');
        },
    }
}

pub fn formatJsNumber(buf: []u8, n: f64) []const u8 {
    if (n == 0) return "0";
    const abs_n = @abs(n);
    // Match JS Number.prototype.toString(): scientific notation for >= 1e21 or < 1e-6
    if (abs_n >= 1e21 or abs_n < 1e-6) {
        return std.fmt.bufPrint(buf, "{e}", .{n}) catch unreachable;
    }
    // Integer fast path for safe JS integers (-9007199254740991..9007199254740991)
    if (@trunc(n) == n and abs_n <= 9007199254740991.0) {
        const iv: i64 = @intFromFloat(n);
        return std.fmt.bufPrint(buf, "{d}", .{iv}) catch unreachable;
    }
    return std.fmt.bufPrint(buf, "{d}", .{n}) catch std.fmt.bufPrint(buf, "{e}", .{n}) catch unreachable;
}

test {
    _ = @import("test/json.test.zig");
    _ = @import("test/edit.test.zig");
    _ = @import("test/format.test.zig");
    _ = @import("test/stringIntern.test.zig");
}
