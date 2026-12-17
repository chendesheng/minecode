// Port of `src/vs/workbench/contrib/multiDiffEditor/test/browser/multiDiffEditorLayoutDebug.test.ts`.
const std = @import("std");
const testing = std.testing;
const debug = @import("../../browser/multiDiffEditorLayoutDebug.zig");

fn parse(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{ .allocate = .alloc_always });
}
fn expectPatch(previous: []const u8, next: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const patch = try debug.createJsonPatch(a, try parse(a, previous), try parse(a, next));
    const operations = try std.json.Stringify.valueAlloc(a, patch.operations, .{ .emit_null_optional_fields = false });
    try testing.expectEqualStrings(expected, operations);
    const result = try debug.applyJsonPatchToText(a, previous, patch);
    const normalized = try std.json.Stringify.valueAlloc(a, try parse(a, result), .{});
    try testing.expectEqualStrings(next, normalized);
}

test "MultiDiffEditorLayoutDebug: creates and applies structural JSON patches" {
    try expectPatch(
        \\{"scrollTop":10,"items":[{"label":"a","height":20,"visible":true},{"label":"b","height":30,"visible":false}],"obsolete":true}
    ,
        \\{"scrollTop":15,"items":[{"label":"a","height":25,"visible":true},{"label":"b","height":30,"visible":true}],"added":"value"}
    ,
        \\[{"op":"remove","path":"/obsolete"},{"op":"replace","path":"/scrollTop","value":15},{"op":"replace","path":"/items/0/height","value":25},{"op":"replace","path":"/items/1/visible","value":true},{"op":"add","path":"/added","value":"value"}]
    );
}

test "MultiDiffEditorLayoutDebug: escapes JSON pointer segments" {
    try expectPatch(
        \\{"a/b":{"~key":1}}
    ,
        \\{"a/b":{"~key":2}}
    ,
        \\[{"op":"replace","path":"/a~1b/~0key","value":2}]
    );
}

test "MultiDiffEditorLayoutDebug: treats undefined object properties as absent JSON properties" {
    // Zig JSON objects represent undefined by omitting the field.
    try expectPatch(
        \\{"removed":{"value":1},"nested":{"removed":{"value":2}}}
    ,
        \\{"nested":{"added":{"value":4}},"added":{"value":3}}
    ,
        \\[{"op":"remove","path":"/removed"},{"op":"remove","path":"/nested/removed"},{"op":"add","path":"/nested/added","value":{"value":4}},{"op":"add","path":"/added","value":{"value":3}}]
    );
    // Preserve upstream next-object traversal order even when the added
    // property is enumerated before the nested property.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const patch = try debug.createJsonPatch(a, try parse(a,
        \\{"removed":{"value":1},"nested":{"removed":{"value":2}}}
    ), try parse(a,
        \\{"added":{"value":3},"nested":{"added":{"value":4}}}
    ));
    const actual = try std.json.Stringify.valueAlloc(a, patch.operations, .{ .emit_null_optional_fields = false });
    try testing.expectEqualStrings(
        \\[{"op":"remove","path":"/removed"},{"op":"add","path":"/added","value":{"value":3}},{"op":"remove","path":"/nested/removed"},{"op":"add","path":"/nested/added","value":{"value":4}}]
    , actual);
}

test "MultiDiffEditorLayoutDebug: composes nested patches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const initial = "{\"value\":1,\"nested\":{\"enabled\":false}}";
    const updated = "{\"value\":2,\"nested\":{\"enabled\":false}}";
    const final = "{\"value\":2,\"nested\":{\"enabled\":true}}";
    const first = try debug.createJsonPatch(a, try parse(a, initial), try parse(a, updated));
    const second = try debug.createJsonPatch(a, try parse(a, updated), try parse(a, final));
    const result = try debug.applyJsonPatchToText(a, initial, .{ .children = &.{ first, .{ .children = &.{second} } } });
    const normalized = try std.json.Stringify.valueAlloc(a, try parse(a, result), .{});
    try testing.expectEqualStrings(final, normalized);
}

const multi_diff_editor_mod = @import("../../browser/multiDiffEditor.zig");
const Io = std.Io;
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn MountedTests(comptime Host: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Host.TerminalWorkbench, createView);
    const Workbench = Host.TerminalWorkbench;
    return struct {
        test "Workbench: serialize and restore multiple diff layout debug log follows the source until disposal" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "changed.txt", .data = "new text\nsecond line\n" });
            const path = try tmp.dir.realPathFileAlloc(io, "changed.txt", a);
            defer a.free(path);
            var uri = try @import("../../../../../base/common/uri.zig").URI.file(a, path);
            defer uri.deinit();
            const encoded = try uri.toStringEncoded(a);
            defer a.free(encoded);
            const window = try TestWindow.init(a, io, &.{}, 120, 25);
            defer window.deinit();
            const wb = window.workbench;
            try wb.editor_api.openMultiDiffResources(.{ .multiDiffSource = try std.Uri.parse("multi-diff-editor:layout-debug"), .resources = &.{.{ .modified = try std.Uri.parse(encoded) }} });
            const source_group = wb.activePane().?;
            const multi = multi_diff_editor_mod.fromTab(wb.activeTab().?) orelse return error.TestExpectedMultiDiffTab;
            for (0..6000) |_| {
                if (!multi.widget.getViewModel().?.isLoading()) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const vm = multi.widget.getViewModel().?;
            try std.testing.expectEqual(@as(usize, 1), vm.items().len);
            try wb.commands.execute("multiDiffEditor.openLayoutDebug");
            const debug_group = wb.activePane().?;
            try std.testing.expect(debug_group != source_group);
            const log = wb.activeTab().?.text_resource_input orelse return error.TestExpectedLayoutDebugInput;
            try std.testing.expectEqualStrings("inmemory", log.document.model.uri().scheme);
            try std.testing.expect(wb.activeTab().?.editor.isReadOnly());
            const log_line = try log.document.model.getLineContent(1);
            defer log_line.deinit();
            const initial = try std.json.parseFromSlice(std.json.Value, a, log_line.items, .{});
            defer initial.deinit();
            const state = initial.value.object.get("set").?.object;
            try std.testing.expect(state.contains("scrollDimensions"));
            try std.testing.expect(state.contains("layout"));
            try std.testing.expectEqual(@as(usize, 1), state.get("items").?.array.items.len);
            try std.testing.expectEqualStrings("changed.txt", state.get("items").?.array.items[0].object.get("label").?.string);
            const before = log.document.model.getLineCount();
            try vm.items()[0].setCollapsed(true);
            try std.testing.expect(log.document.model.getLineCount() > before);
            var contents = try log.document.model.getValue(null, false);
            defer contents.deinit();
            try std.testing.expect(std.mem.indexOf(u8, contents.items, "\"patch\":") != null);
            try std.testing.expect(std.mem.indexOf(u8, contents.items, "/items/0/collapsed") != null);
            source_group.focus();
            try wb.commands.execute("workbench.action.closeActiveEditor");
            try std.testing.expect(debug_group.activeTab().?.text_resource_input == log);
            debug_group.focus();
            try wb.commands.execute("workbench.action.closeActiveEditor");
        }
    };
}
