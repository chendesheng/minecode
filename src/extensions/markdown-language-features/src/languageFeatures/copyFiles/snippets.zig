// Port of `extensions/markdown-language-features/src/languageFeatures/copyFiles/snippets.ts`.
//
// Upstream resolves `${name}` / `${name/pattern/replacement/}` variables with a
// JavaScript `RegExp`. This port keeps the variable grammar but replaces the
// `RegExp` with a bounded transform matcher that supports the syntax used by
// snippet-variable transforms: literals, `.`, capture groups, `+`, `*`, `?`
// and `^`/`$` anchors, plus `$1`..`$9`, `$&` and `$$` in the replacement.
// Unsupported pattern syntax falls back to the untransformed variable value
// (upstream logs and does the same in `copyFiles.ts`; `resolveSnippet` would
// throw, so this is the documented terminal-side adaptation).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Variables = std.StringHashMap([]const u8);

/// Resolves variables in a VS Code snippet style string.
pub fn resolveSnippet(arena: Allocator, snippet_string: []const u8, vars: *const Variables) ![]const u8 {
    return resolveVariables(arena, snippet_string, vars, false);
}

/// Shared `${name}` expansion used by `resolveSnippet` and the copy-destination
/// setting resolver in `copyFiles.ts`.
pub fn resolveVariables(
    arena: Allocator,
    text: []const u8,
    vars: *const Variables,
    allow_empty_replacement: bool,
) ![]const u8 {
    var out = std.array_list.Managed(u8).init(arena);
    errdefer out.deinit();

    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\\' and index + 1 < text.len and text[index + 1] == '$') {
            try out.append('$');
            index += 2;
            continue;
        }
        if (text[index] == '$' and index + 1 < text.len and text[index + 1] == '{') {
            if (try resolveVariableAt(arena, text, index, vars, allow_empty_replacement)) |resolved| {
                try out.appendSlice(resolved.value);
                index = resolved.next;
                continue;
            }
        }
        try out.append(text[index]);
        index += 1;
    }
    return out.toOwnedSlice();
}

const ResolvedVariable = struct { value: []const u8, next: usize };

fn isWord(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn resolveVariableAt(
    arena: Allocator,
    text: []const u8,
    start: usize,
    vars: *const Variables,
    allow_empty_replacement: bool,
) !?ResolvedVariable {
    var index = start + 2; // past `${`
    const name_start = index;
    while (index < text.len and isWord(text[index])) index += 1;
    if (index == name_start) return null;
    const name = text[name_start..index];

    if (index < text.len and text[index] == '}') {
        const entry = vars.get(name) orelse return null;
        return .{ .value = entry, .next = index + 1 };
    }
    if (index >= text.len or text[index] != '/') return null;

    // Pattern: everything until the first unescaped `/`. `\\` escapes the next
    // character (including `\/` and `\}`), as in the upstream pattern.
    const pattern_start = index + 1;
    var cursor = pattern_start;
    while (cursor < text.len) {
        const ch = text[cursor];
        if (ch == '\\') {
            if (cursor + 1 >= text.len) return null;
            cursor += 2;
            continue;
        }
        if (ch == '/') break;
        if (ch == '}') return null;
        cursor += 1;
    }
    if (cursor >= text.len or cursor == pattern_start) return null;
    const pattern = text[pattern_start..cursor];

    // Replacement: everything until the first unescaped `/` that is followed
    // by the closing `}`.
    const replacement_start = cursor + 1;
    cursor = replacement_start;
    while (cursor < text.len) {
        const ch = text[cursor];
        if (ch == '\\') {
            if (cursor + 1 >= text.len) return null;
            cursor += 2;
            continue;
        }
        if (ch == '/') break;
        if (ch == '}') return null;
        cursor += 1;
    }
    if (cursor >= text.len) return null;
    const replacement = text[replacement_start..cursor];
    if (!allow_empty_replacement and replacement.len == 0) return null;
    if (cursor + 1 >= text.len or text[cursor + 1] != '}') return null;
    const next = cursor + 2;

    const entry = vars.get(name) orelse return null;
    const transformed = applyTransform(arena, entry, pattern, replacement) catch
        try arena.dupe(u8, entry);
    return .{ .value = transformed, .next = next };
}

// --- bounded transform matcher -------------------------------------------

const max_groups = 10;

const Node = union(enum) {
    literal: u8,
    any,
    anchor_start,
    anchor_end,
    group: struct { index: usize, children: []const *const Node },
    repeat: struct { child: *const Node, min: usize, max: ?usize },
};

const TransformError = error{ InvalidTransformPattern, TransformTooComplex, OutOfMemory };

const AstParser = struct {
    arena: Allocator,
    pattern: []const u8,
    index: usize = 0,
    group_count: usize = 0,

    fn parseSequence(self: *AstParser, stop_at_paren: bool) TransformError![]const *const Node {
        var nodes = std.array_list.Managed(*const Node).init(self.arena);
        errdefer nodes.deinit();
        while (self.index < self.pattern.len) {
            if (stop_at_paren and self.pattern[self.index] == ')') break;
            try nodes.append(try self.parseAtom());
        }
        return nodes.toOwnedSlice();
    }

    fn parseAtom(self: *AstParser) TransformError!*const Node {
        if (self.index >= self.pattern.len) return error.InvalidTransformPattern;
        var node: Node = undefined;
        const ch = self.pattern[self.index];
        switch (ch) {
            '(' => {
                self.index += 1;
                self.group_count += 1;
                if (self.group_count >= max_groups) return error.TransformTooComplex;
                const index = self.group_count;
                const children = try self.parseSequence(true);
                if (self.index >= self.pattern.len or self.pattern[self.index] != ')') {
                    return error.InvalidTransformPattern;
                }
                self.index += 1;
                node = .{ .group = .{ .index = index, .children = children } };
            },
            '\\' => {
                self.index += 1;
                if (self.index >= self.pattern.len) return error.InvalidTransformPattern;
                node = .{ .literal = self.pattern[self.index] };
                self.index += 1;
            },
            '.' => {
                self.index += 1;
                node = .any;
            },
            '^' => {
                self.index += 1;
                node = .anchor_start;
            },
            '$' => {
                self.index += 1;
                node = .anchor_end;
            },
            '[', '|', '+', '*', '?', ')' => return error.InvalidTransformPattern,
            else => {
                self.index += 1;
                node = .{ .literal = ch };
            },
        }

        if (self.index < self.pattern.len) {
            const quantifier = self.pattern[self.index];
            const bounds: ?struct { min: usize, max: ?usize } = switch (quantifier) {
                '+' => .{ .min = 1, .max = null },
                '*' => .{ .min = 0, .max = null },
                '?' => .{ .min = 0, .max = 1 },
                else => null,
            };
            if (bounds) |value| {
                self.index += 1;
                const child = try self.arena.create(Node);
                child.* = node;
                node = .{ .repeat = .{ .child = child, .min = value.min, .max = value.max } };
            }
        }

        const result = try self.arena.create(Node);
        result.* = node;
        return result;
    }
};

const Inst = union(enum) {
    char: u8,
    any,
    anchor_start,
    anchor_end,
    group_start: usize,
    group_end: usize,
    split: struct { first: usize, second: usize },
    jump: usize,
    match,
};

const Compiler = struct {
    insts: *std.array_list.Managed(Inst),

    fn compileNodes(self: *Compiler, nodes: []const *const Node) TransformError!void {
        for (nodes) |node| try self.compileNode(node);
    }

    fn compileNode(self: *Compiler, node: *const Node) TransformError!void {
        switch (node.*) {
            .literal => |ch| try self.insts.append(.{ .char = ch }),
            .any => try self.insts.append(.any),
            .anchor_start => try self.insts.append(.anchor_start),
            .anchor_end => try self.insts.append(.anchor_end),
            .group => |group| {
                try self.insts.append(.{ .group_start = group.index });
                try self.compileNodes(group.children);
                try self.insts.append(.{ .group_end = group.index });
            },
            .repeat => |repeat| try self.compileRepeat(repeat),
        }
    }

    fn compileRepeat(self: *Compiler, repeat: @FieldType(Node, "repeat")) TransformError!void {
        if (repeat.min == 1 and repeat.max == null) {
            // One or more, greedy: child; split(child, exit).
            const start = self.insts.items.len;
            try self.compileNode(repeat.child);
            const split_index = self.insts.items.len;
            try self.insts.append(.{ .split = .{ .first = start, .second = split_index + 1 } });
            return;
        }
        if (repeat.min == 0 and repeat.max == null) {
            // Zero or more, greedy: split(body, exit); body; jump split.
            const split_index = self.insts.items.len;
            try self.insts.append(.{ .split = .{ .first = split_index + 1, .second = 0 } });
            const body = self.insts.items.len;
            try self.compileNode(repeat.child);
            try self.insts.append(.{ .jump = split_index });
            const exit = self.insts.items.len;
            self.insts.items[split_index] = .{ .split = .{ .first = body, .second = exit } };
            return;
        }
        if (repeat.min == 0 and repeat.max == 1) {
            const split_index = self.insts.items.len;
            try self.insts.append(.{ .split = .{ .first = split_index + 1, .second = 0 } });
            const body = self.insts.items.len;
            try self.compileNode(repeat.child);
            const exit = self.insts.items.len;
            self.insts.items[split_index] = .{ .split = .{ .first = body, .second = exit } };
            return;
        }
        return error.InvalidTransformPattern;
    }
};

const Capture = struct {
    start: ?usize = null,
    end: ?usize = null,
};

const Frame = struct {
    pc: usize,
    pos: usize,
    captures: [max_groups]Capture,
};

const Match = struct {
    start: usize,
    end: usize,
    captures: [max_groups]Capture,
};

fn runTransform(
    insts: []const Inst,
    text: []const u8,
    start: usize,
    stack: *std.array_list.Managed(Frame),
) !?Match {
    stack.clearRetainingCapacity();
    var captures: [max_groups]Capture = @splat(.{});
    var pc: usize = 0;
    var pos = start;
    var steps: usize = 0;

    while (true) {
        steps += 1;
        if (steps > 200_000) return error.TransformTooComplex;
        const inst = insts[pc];
        switch (inst) {
            .char => |ch| {
                if (pos >= text.len or text[pos] != ch) {
                    if (stack.pop()) |frame| {
                        pc = frame.pc;
                        pos = frame.pos;
                        captures = frame.captures;
                        continue;
                    }
                    return null;
                }
                pos += 1;
                pc += 1;
            },
            .any => {
                if (pos >= text.len) {
                    if (stack.pop()) |frame| {
                        pc = frame.pc;
                        pos = frame.pos;
                        captures = frame.captures;
                        continue;
                    }
                    return null;
                }
                pos += 1;
                pc += 1;
            },
            .anchor_start => {
                if (pos != 0) {
                    if (stack.pop()) |frame| {
                        pc = frame.pc;
                        pos = frame.pos;
                        captures = frame.captures;
                        continue;
                    }
                    return null;
                }
                pc += 1;
            },
            .anchor_end => {
                if (pos != text.len) {
                    if (stack.pop()) |frame| {
                        pc = frame.pc;
                        pos = frame.pos;
                        captures = frame.captures;
                        continue;
                    }
                    return null;
                }
                pc += 1;
            },
            .group_start => |index| {
                captures[index].start = pos;
                captures[index].end = null;
                pc += 1;
            },
            .group_end => |index| {
                captures[index].end = pos;
                pc += 1;
            },
            .split => |split| {
                try stack.append(.{ .pc = split.second, .pos = pos, .captures = captures });
                pc = split.first;
            },
            .jump => |target| pc = target,
            .match => return .{ .start = start, .end = pos, .captures = captures },
        }
    }
}

fn unescapeTransform(arena: Allocator, text: []const u8) ![]const u8 {
    var out = std.array_list.Managed(u8).init(arena);
    errdefer out.deinit();
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\\' and index + 1 < text.len and text[index + 1] == '/') {
            try out.append('/');
            index += 2;
            continue;
        }
        try out.append(text[index]);
        index += 1;
    }
    return out.toOwnedSlice();
}

/// Applies a single `${name/pattern/replacement/}` transform to `input`.
pub fn applyTransform(
    arena: Allocator,
    input: []const u8,
    pattern_raw: []const u8,
    replacement_raw: []const u8,
) ![]const u8 {
    const pattern = try unescapeTransform(arena, pattern_raw);
    if (pattern.len == 0) return error.InvalidTransformPattern;

    var parser = AstParser{ .arena = arena, .pattern = pattern };
    const nodes = try parser.parseSequence(false);
    if (parser.index != pattern.len) return error.InvalidTransformPattern;

    var insts = std.array_list.Managed(Inst).init(arena);
    var compiler = Compiler{ .insts = &insts };
    try compiler.compileNodes(nodes);
    try insts.append(.match);

    var stack = std.array_list.Managed(Frame).init(arena);
    var match: ?Match = null;
    var start: usize = 0;
    while (start <= input.len) : (start += 1) {
        if (try runTransform(insts.items, input, start, &stack)) |found| {
            match = found;
            break;
        }
    }

    const found = match orelse return try arena.dupe(u8, input);
    const replacement = try unescapeTransform(arena, replacement_raw);
    const expansion = try expandReplacement(arena, replacement, input, found, @intCast(parser.group_count));

    var out = std.array_list.Managed(u8).init(arena);
    errdefer out.deinit();
    try out.appendSlice(input[0..found.start]);
    try out.appendSlice(expansion);
    try out.appendSlice(input[found.end..]);
    return out.toOwnedSlice();
}

fn expandReplacement(
    arena: Allocator,
    replacement: []const u8,
    input: []const u8,
    found: Match,
    group_count: usize,
) ![]const u8 {
    var out = std.array_list.Managed(u8).init(arena);
    errdefer out.deinit();
    var index: usize = 0;
    while (index < replacement.len) {
        if (replacement[index] == '$' and index + 1 < replacement.len) {
            const next = replacement[index + 1];
            if (next == '$') {
                try out.append('$');
                index += 2;
                continue;
            }
            if (next == '&') {
                try out.appendSlice(input[found.start..found.end]);
                index += 2;
                continue;
            }
            if (next >= '1' and next <= '9') {
                const group_index: usize = next - '0';
                if (group_index <= group_count) {
                    const capture = found.captures[group_index];
                    if (capture.start != null and capture.end != null) {
                        try out.appendSlice(input[capture.start.?..capture.end.?]);
                    }
                    index += 2;
                    continue;
                }
            }
        }
        try out.append(replacement[index]);
        index += 1;
    }
    return out.toOwnedSlice();
}

const testing = std.testing;

test "snippets: resolve variables and transforms" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var vars = Variables.init(arena);
    try vars.put("fileName", "img.png");
    try vars.put("src", "cat.png");
    try vars.put("title", "A cat");

    try testing.expectEqualStrings("img.png", try resolveSnippet(arena, "${fileName}", &vars));
    try testing.expectEqualStrings("cat.png", try resolveSnippet(arena, "${src}", &vars));
    try testing.expectEqualStrings("${missing}", try resolveSnippet(arena, "${missing}", &vars));
    try testing.expectEqualStrings("$", try resolveSnippet(arena, "\\$", &vars));
    try testing.expectEqualStrings("img.gif", try resolveVariables(arena, "${fileName/.png/.gif/}", &vars, false));
    try testing.expectEqualStrings("png.img", try resolveVariables(arena, "${fileName/(.+)\\.(.+)/$2.$1/}", &vars, false));
    try testing.expectEqualStrings("x/y", try resolveVariables(arena, "${fileName/(.+)/x\\/y/}", &vars, false));
}
