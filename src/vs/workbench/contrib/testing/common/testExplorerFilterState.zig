// Port of src/vs/workbench/contrib/testing/common/testExplorerFilterState.ts.
// The view subscribes to the shared filter input's delayed change event.
// Filter history and fuzzy mode live for the window lifetime.
const std = @import("std");
const types = @import("testTypes.zig");
const Allocator = std.mem.Allocator;

pub const Term = enum {
    failed,
    executed,
    doc,
    openedFiles,
    hidden,
    pub fn text(self: Term) []const u8 {
        return switch (self) {
            inline else => |tag| "@" ++ @tagName(tag),
        };
    }
};

pub const TestExplorerFilterState = struct {
    const Pattern = struct { include: bool, text: []const u8 };
    arena: std.heap.ArenaAllocator,
    terms: std.EnumSet(Term) = .empty,
    globs: std.ArrayList(Pattern) = .empty,
    tags: std.ArrayList(Pattern) = .empty,
    fuzzy: bool = false,
    text: []const u8 = "",

    pub fn init(a: Allocator) TestExplorerFilterState {
        return .{ .arena = .init(a) };
    }

    pub fn deinit(self: *TestExplorerFilterState) void {
        self.arena.deinit();
    }

    pub fn setText(self: *TestExplorerFilterState, value: []const u8) !void {
        var next = init(self.arena.child_allocator);
        errdefer next.deinit();
        next.fuzzy = self.fuzzy;
        try next.parse(value);
        self.deinit();
        self.* = next;
    }

    fn parse(self: *TestExplorerFilterState, value: []const u8) !void {
        const a = self.arena.allocator();
        self.text = try a.dupe(u8, value);
        var plain: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, value, i, '@')) |at| {
            const negative = at > start and value[at - 1] == '!';
            const offset = if (negative) at - 1 else at;
            i = at + 1;
            while (i < value.len and std.mem.indexOfScalar(u8, " ,:", value[i]) == null) i += 1;
            if (i == at + 1) continue;
            const name = value[at + 1 .. i];
            if (i < value.len and value[i] == ':') {
                i += 1;
                const quoted = i < value.len and (value[i] == '"' or value[i] == '\'');
                const delimiter = if (quoted) value[i] else ' ';
                if (quoted) i += 1;
                var tag: std.ArrayList(u8) = .empty;
                try tag.appendSlice(a, name);
                try tag.append(a, 0);
                while (i < value.len and value[i] != delimiter) : (i += 1) {
                    if (value[i] == '\\' and i + 1 < value.len) i += 1;
                    try tag.append(a, value[i]);
                }
                if (i < value.len) i += 1;
                try self.tags.append(a, .{ .include = !negative, .text = tag.items });
            } else {
                if (negative) continue;
                self.terms.insert(std.meta.stringToEnum(Term, name) orelse continue);
            }
            try plain.appendSlice(a, value[start..offset]);
            start = i;
        }
        try plain.appendSlice(a, std.mem.trim(u8, value[start..], " \t\r\n"));
        // splitGlobAware keeps commas inside brackets and braces.
        start = 0;
        var braces = false;
        var brackets = false;
        for (0..plain.items.len + 1) |end| {
            if (end < plain.items.len) switch (plain.items[end]) {
                '{' => braces = true,
                '}' => braces = false,
                '[' => brackets = true,
                ']' => brackets = false,
                ',' => if (braces or brackets) continue,
                else => continue,
            };
            if (end < plain.items.len and plain.items[end] != ',') continue;
            const part = std.mem.trim(u8, plain.items[start..end], " \t\r\n");
            start = end + 1;
            if (part.len > 0) try self.globs.append(a, .{ .include = part[0] != '!', .text = if (part[0] == '!') part[1..] else part });
        }
    }

    pub fn testTags(self: *const TestExplorerFilterState, tags: types.Value) bool {
        var has_include = false;
        var included = false;
        for (self.tags.items) |pattern| {
            has_include = has_include or pattern.include;
            if (tags != .array) continue;
            for (tags.array.items) |tag| {
                if (tag != .string or !std.mem.eql(u8, tag.string, pattern.text)) continue;
                if (!pattern.include) return false;
                included = true;
            }
        }
        return !has_include or included;
    }

    pub fn testLabel(self: *const TestExplorerFilterState, label: []const u8) ?bool {
        if (self.globs.items.len == 0) return true;
        var result: ?bool = if (self.globs.items[0].include) null else true;
        for (self.globs.items) |part| {
            if (if (self.fuzzy) fuzzyContains(label, part.text) else std.ascii.findIgnoreCase(label, part.text) != null) result = part.include;
        }
        return result;
    }

    fn fuzzyContains(haystack: []const u8, needle: []const u8) bool {
        var rest = haystack;
        for (needle) |c| {
            while (rest.len > 0 and std.ascii.toLower(rest[0]) != std.ascii.toLower(c)) rest = rest[1..];
            if (rest.len == 0) return false;
            rest = rest[1..];
        }
        return true;
    }
};

test "Test Explorer: filter terms, quoted controller tags, exclusions and literal at signs" {
    var state = TestExplorerFilterState.init(std.testing.allocator);
    defer state.deinit();
    try state.setText("@hello:world foo, !bar @doc !@foo:bar");
    try std.testing.expect(state.terms.contains(.doc));
    try std.testing.expectEqual(true, state.testLabel("Foo"));
    try std.testing.expectEqual(false, state.testLabel("foobar"));
    try std.testing.expectEqualStrings("hello\x00world", state.tags.items[0].text);
    try std.testing.expect(!state.tags.items[1].include);
    try state.setText("@hello:\"world\\\"1\" @foo:'bar baz' @smoke @doc hello");
    try std.testing.expectEqualStrings("hello\x00world\"1", state.tags.items[0].text);
    try std.testing.expectEqualStrings("foo\x00bar baz", state.tags.items[1].text);
    try std.testing.expectEqualStrings("@smoke hello", state.globs.items[0].text);
    try state.setText("!@smoke");
    try std.testing.expectEqual(false, state.testLabel("@smoke"));
    try std.testing.expectEqual(true, state.testLabel("other"));
}
