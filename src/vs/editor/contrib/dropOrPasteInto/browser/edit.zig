// Port of `src/vs/editor/contrib/dropOrPasteInto/browser/edit.ts`.
//
// Terminal adaptation: `createCombinedWorkspaceEdit` allocates every owned
// string from the caller-supplied allocator (normally an `ArenaAllocator`
// owned by the operation), because Zig workspace edits have no GC lifetime.
const std = @import("std");
const Allocator = std.mem.Allocator;

const languages = @import("../../../common/languages.zig");
const Range = @import("../../../common/core/range.zig").Range;
const snippet_parser = @import("../../snippet/browser/snippetParser.zig");

/// Upstream has an overloaded `DocumentPasteEdit | DocumentDropEdit`
/// parameter; Zig uses an explicit tagged union for the same contract.
pub const DropOrPasteEdit = union(enum) {
    paste: languages.DocumentPasteEdit,
    drop: languages.DocumentDropEdit,

    pub fn yieldMetadata(self: DropOrPasteEdit) languages.DropOrPasteEditMetadata {
        return switch (self) {
            .paste => |edit| edit.yieldMetadata(),
            .drop => |edit| edit.yieldMetadata(),
        };
    }
};

/// Builds the `WorkspaceEdit` that applies the insert text at every range plus
/// any additional edits. All returned ranges and strings are owned by
/// `allocator`.
pub fn createCombinedWorkspaceEdit(
    allocator: Allocator,
    uri: std.Uri,
    ranges: []const Range,
    edit: DropOrPasteEdit,
) !languages.WorkspaceEdit {
    const insert_text = switch (edit) {
        .paste => |value| value.insert_text,
        .drop => |value| value.insert_text,
    };
    const additional_edit: ?languages.WorkspaceEdit = switch (edit) {
        .paste => |value| value.additional_edit,
        .drop => |value| value.additional_edit,
    };

    const is_empty = switch (insert_text) {
        .plain => |value| value.len == 0,
        .snippet => |value| value.len == 0,
    };
    // If the edit insert text is empty, skip applying at each range.
    if (is_empty) {
        if (additional_edit) |additional| return .{ .edits = additional.edits };
        return .{ .edits = &.{} };
    }

    var edits = std.array_list.Managed(languages.WorkspaceResourceEdit).init(allocator);
    errdefer edits.deinit();

    const snippet = switch (insert_text) {
        .plain => |value| blk: {
            const escaped = try snippet_parser.escape(allocator, value);
            const with_tabstop = try std.mem.concat(allocator, u8, &.{ escaped, "$0" });
            break :blk with_tabstop;
        },
        .snippet => |value| try allocator.dupe(u8, value),
    };

    for (ranges) |range| {
        try edits.append(.{ .text = .{
            .resource = uri,
            .range = range,
            .text = snippet,
            .insert_as_snippet = true,
        } });
    }
    if (additional_edit) |additional| {
        for (additional.edits) |additional_resource_edit| try edits.append(additional_resource_edit);
    }
    return .{ .edits = try edits.toOwnedSlice() };
}

/// Port of `sortEditsByYieldTo`. `T` exposes `yieldMetadata()`; the returned
/// slice is owned by the caller.
pub fn sortEditsByYieldTo(comptime T: type, allocator: Allocator, edits: []const T) ![]T {
    comptime {
        if (!@hasDecl(T, "yieldMetadata")) @compileError("sortEditsByYieldTo requires T.yieldMetadata()");
    }

    if (edits.len == 0) return allocator.alloc(T, 0);

    var adjacency = try allocator.alloc(std.array_list.Managed(usize), edits.len);
    defer {
        for (adjacency) |*list| list.deinit();
        allocator.free(adjacency);
    }
    for (adjacency) |*list| list.* = std.array_list.Managed(usize).init(allocator);

    var has_edges = false;
    for (edits, 0..) |edit, edit_index| {
        const metadata = edit.yieldMetadata();
        for (metadata.yield_to) |yield_to| {
            for (edits, 0..) |other, other_index| {
                if (other_index == edit_index) continue;
                if (yieldsTo(yield_to, other.yieldMetadata())) {
                    try adjacency[edit_index].append(other_index);
                    has_edges = true;
                }
            }
        }
    }

    if (!has_edges) return allocator.dupe(T, edits);

    const Sorter = struct {
        allocator: Allocator,
        edits: []const T,
        adjacency: []const std.array_list.Managed(usize),
        visited: []bool,
        temp: []bool,
        result: std.array_list.Managed(T),

        fn visit(self: *@This(), node: usize) !void {
            if (self.temp[node]) {
                // Upstream logs a warning and stops expanding the cycle.
                return;
            }
            if (self.visited[node]) return;
            self.temp[node] = true;
            for (self.adjacency[node].items) |dependency| try self.visit(dependency);
            self.temp[node] = false;
            self.visited[node] = true;
            try self.result.append(self.edits[node]);
        }
    };

    const visited = try allocator.alloc(bool, edits.len);
    defer allocator.free(visited);
    @memset(visited, false);
    const temp = try allocator.alloc(bool, edits.len);
    defer allocator.free(temp);
    @memset(temp, false);

    var sorter = Sorter{
        .allocator = allocator,
        .edits = edits,
        .adjacency = adjacency,
        .visited = visited,
        .temp = temp,
        .result = std.array_list.Managed(T).init(allocator),
    };
    errdefer sorter.result.deinit();

    for (edits, 0..) |_, index| try sorter.visit(index);
    return try sorter.result.toOwnedSlice();
}

fn yieldsTo(yield_to: languages.DropYieldTo, other: languages.DropOrPasteEditMetadata) bool {
    return switch (yield_to) {
        .mime_type => |mime_type| other.handled_mime_type != null and
            std.mem.eql(u8, mime_type, other.handled_mime_type.?),
        .kind => |kind| other.kind != null and kind.contains(other.kind.?),
    };
}

test "createCombinedWorkspaceEdit: plain text is escaped and gets a final tabstop" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const uri = try std.Uri.parse("file:///test.txt");
    const edit = DropOrPasteEdit{ .paste = .{
        .title = "test",
        .insert_text = .{ .plain = "a$b}c\\d" },
    } };
    const workspace_edit = try createCombinedWorkspaceEdit(arena.allocator(), uri, &.{Range.init(1, 1, 1, 1)}, edit);
    try std.testing.expectEqual(@as(usize, 1), workspace_edit.edits.len);
    const text_edit = workspace_edit.edits[0].text;
    try std.testing.expectEqualStrings("a\\$b\\}c\\\\d$0", text_edit.text);
    try std.testing.expect(text_edit.insert_as_snippet);
}

test "createCombinedWorkspaceEdit: empty insert text only applies additional edits" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const uri = try std.Uri.parse("file:///test.txt");
    const additional = languages.WorkspaceEdit{ .edits = &.{
        .{ .text = .{ .resource = uri, .range = Range.init(2, 1, 2, 2), .text = "x" } },
    } };
    const edit = DropOrPasteEdit{ .drop = .{
        .title = "test",
        .insert_text = .{ .plain = "" },
        .additional_edit = additional,
    } };
    const workspace_edit = try createCombinedWorkspaceEdit(arena.allocator(), uri, &.{Range.init(1, 1, 1, 1)}, edit);
    try std.testing.expectEqual(@as(usize, 1), workspace_edit.edits.len);
    try std.testing.expectEqualStrings("x", workspace_edit.edits[0].text.text);
}
