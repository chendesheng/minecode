// Port of
// `extensions/markdown-language-features/src/test/openDocumentLink.test.ts`.

const std = @import("std");
const testing = std.testing;
const uri_mod = @import("../util/uri.zig");
const open = @import("../util/openDocumentLink.zig");

fn absoluteUriString(arena: std.mem.Allocator, text: []const u8) !?[]const u8 {
    const uri = (try open.getAbsoluteUri(arena, text)) orelse return null;
    return try uri_mod.formatEncoded(arena, uri);
}

test "Open Markdown document link: recognizes absolute links without treating relative links as URIs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Cases = struct {
        github: ?[]const u8,
        session: ?[]const u8,
        file: ?[]const u8,
        windows_forward_slash: ?[]const u8,
        windows_backslash: ?[]const u8,
        relative: ?[]const u8,
    };
    const actual = Cases{
        .github = try absoluteUriString(arena, "https://github.com/microsoft/vscode/issues/123"),
        .session = try absoluteUriString(arena, "agent-host-session://copilotcli/session-id?chat=chat-id"),
        .file = try absoluteUriString(arena, "file:///workspace/readme.md"),
        .windows_forward_slash = try absoluteUriString(arena, "C:/workspace/readme.md"),
        .windows_backslash = try absoluteUriString(arena, "C:\\workspace\\readme.md"),
        .relative = try absoluteUriString(arena, "./readme.md"),
    };
    const expected = Cases{
        .github = "https://github.com/microsoft/vscode/issues/123",
        .session = "agent-host-session://copilotcli/session-id?chat%3Dchat-id",
        .file = "file:///workspace/readme.md",
        .windows_forward_slash = null,
        .windows_backslash = null,
        .relative = null,
    };
    try testing.expectEqualDeep(expected, actual);
}

fn rangeArray(range: ?open.Range) ?[4]usize {
    const value = range orelse return null;
    return .{ value.start.line, value.start.character, value.end.line, value.end.character };
}

test "Open Markdown document link: converts resolved link positions and ranges to editor selections" {
    const position = open.PositionOrRange{ .position = .{ .line = 3, .character = 4 } };
    const range = open.PositionOrRange{ .range = .{
        .start = .{ .line = 5, .character = 6 },
        .end = .{ .line = 7, .character = 8 },
    } };
    const invalid = open.PositionOrRange{ .position = .{ .line = -1, .character = 0 } };

    const Cases = struct {
        position: ?[4]usize,
        range: ?[4]usize,
        invalid: ?[4]usize,
        missing: ?[4]usize,
    };
    const actual = Cases{
        .position = rangeArray(open.getRangeFromPositionOrRange(position)),
        .range = rangeArray(open.getRangeFromPositionOrRange(range)),
        .invalid = rangeArray(open.getRangeFromPositionOrRange(invalid)),
        .missing = rangeArray(open.getRangeFromPositionOrRange(null)),
    };
    const expected = Cases{
        .position = .{ 3, 4, 3, 4 },
        .range = .{ 5, 6, 7, 8 },
        .invalid = null,
        .missing = null,
    };
    try testing.expectEqualDeep(expected, actual);
}

test "Open Markdown document link: resolves absolute external links without the language server" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const FakeClient = struct {
        calls: *usize,

        fn resolve(context: *const anyopaque, _: std.mem.Allocator, _: []const u8, _: uri_mod.URI) !?open.ResolvedDocumentLinkTarget {
            const self: *const @This() = @ptrCast(@alignCast(context));
            self.calls.* += 1;
            return null;
        }
    };

    var calls: usize = 0;
    var client = FakeClient{ .calls = &calls };
    const opener = open.MdLinkOpener.init(&client, FakeClient.resolve);
    const from_resource = try uri_mod.parse(arena, "file:///workspace/readme.md");

    const target = (try opener.resolveDocumentLink(arena, "https://example.com/docs#section", from_resource)).?;

    try testing.expectEqual(@as(usize, 0), calls);
    try testing.expectEqual(open.TargetKind.external, target.kind);
    try testing.expectEqualStrings("https://example.com/docs#section", try uri_mod.formatEncoded(arena, target.uri));
}

test "Open Markdown document link: computes fragment selection and view column data" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = open.ResolvedDocumentLinkTarget{
        .kind = .file,
        .uri = try uri_mod.parse(arena, "file:///workspace/readme.md"),
    };
    const request = (try open.prepareOpenRequest(arena, "readme.md#L2,3-L4,5", target, null, 7)).?;
    switch (request) {
        .open => |payload| {
            try testing.expectEqual(@as(?i64, 7), payload.view_column);
            try testing.expectEqualStrings("file:///workspace/readme.md#L2,3-L4,5", try uri_mod.format(arena, payload.uri));
            const selection = payload.selection.?;
            try testing.expectEqual(@as(usize, 1), selection.start.line);
            try testing.expectEqual(@as(usize, 2), selection.start.character);
            try testing.expectEqual(@as(usize, 3), selection.end.line);
            try testing.expectEqual(@as(usize, 4), selection.end.character);
        },
        else => return error.TestUnexpectedResult,
    }
}
