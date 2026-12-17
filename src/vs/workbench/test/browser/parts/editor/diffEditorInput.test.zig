// Port of src/vs/workbench/test/browser/parts/editor/diffEditorInput.test.ts.
// The terminal also swaps operands in place.
const std = @import("std");
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const DiffEditorInput = @import("../../../../common/editor/diffEditorInput.zig").DiffEditorInput;
const Capabilities = @import("../../../../common/editor.zig").EditorInputCapabilities;

test "DiffEditorInput labels and forced descriptions" {
    const testing = std.testing;
    var original = EditorInput.init(testing.allocator, "one");
    defer original.deinit();
    var modified = EditorInput.init(testing.allocator, "two");
    defer modified.deinit();
    const diff = try DiffEditorInput.init(testing.allocator, null, null, &original, &modified);
    defer diff.destroy();
    try testing.expectEqualStrings("one ↔ two", diff.base.getName());
    try testing.expect(diff.base.capabilities & Capabilities.ForceDescription == 0);

    modified.name = "one";
    const preferred = try DiffEditorInput.init(testing.allocator, "preferred", "desc", &original, &modified);
    defer preferred.destroy();
    try testing.expectEqualStrings("preferred", preferred.base.getName());
    try testing.expectEqualStrings("desc", preferred.base.getDescription(.MEDIUM).?);
    try testing.expectEqualStrings("preferred desc (one)", preferred.base.getTitle(.LONG));
    try testing.expect(preferred.base.capabilities & Capabilities.ForceDescription == 0);
}

test "DiffEditorInput forces descriptions only when they distinguish identical names" {
    const testing = std.testing;
    var left = EditorInput.init(testing.allocator, "same");
    defer left.deinit();
    var right = EditorInput.init(testing.allocator, "same");
    defer right.deinit();
    for ([_]struct { ?[]const u8, ?[]const u8, bool }{
        .{ "folder", "folder", false },
        .{ "folder-a", "folder-b", true },
        .{ null, null, false },
        .{ "folder", null, false },
        .{ "", "folder", false },
    }) |case| {
        left.description = case[0];
        right.description = case[1];
        const diff = try DiffEditorInput.init(testing.allocator, null, null, &left, &right);
        defer diff.destroy();
        try testing.expectEqual(case[2], diff.base.capabilities & Capabilities.ForceDescription != 0);
        if (case[2]) {
            const named = try DiffEditorInput.init(testing.allocator, "custom", null, &left, &right);
            defer named.destroy();
            try testing.expect(named.base.capabilities & Capabilities.ForceDescription == 0);
            try testing.expect(diff.base.matches(.{ .input = &named.base }));
            try testing.expect(named.base.matches(.{ .input = &diff.base }));
            try testing.expectEqualStrings("folder-a - folder-b", diff.base.getDescription(.LONG).?);
            try testing.expectEqualStrings("folder-a - folder-b", diff.base.getDescription(.MEDIUM).?);
        }
    }
}

test "DiffEditorInput: forwards primary dirty state and rebinds when swapped" {
    const testing = std.testing;
    var original = EditorInput.init(testing.allocator, "original");
    defer original.deinit();
    var modified = EditorInput.init(testing.allocator, "modified");
    defer modified.deinit();
    const input = try DiffEditorInput.init(testing.allocator, "Comparison", null, &original, &modified);
    defer input.destroy();
    const Counter = struct {
        count: usize = 0,
        fn changed(_: void, self: *@This()) !void {
            self.count += 1;
        }
    };
    var counter: Counter = .{};
    _ = try input.base.on_did_change_dirty.listen(&counter, Counter.changed);
    try original.setCapabilities(Capabilities.RequiresTrust);
    try modified.setCapabilities(Capabilities.CanSplitInGroup);
    try testing.expectEqual(Capabilities.MultipleEditors | Capabilities.RequiresTrust, input.base.capabilities);
    try original.setDirty(true);
    try testing.expect(!input.base.isDirty());
    try testing.expectEqual(@as(usize, 0), counter.count);
    try modified.setDirty(true);
    try testing.expect(input.base.isDirty());
    try testing.expectEqual(@as(usize, 1), counter.count);
    try input.setSides(&modified, &original);
    try testing.expectEqualStrings("Comparison (modified ↔ original)", input.base.getTitle(.SHORT));
    try modified.setDirty(false);
    try testing.expect(input.base.isDirty());
    try testing.expectEqual(@as(usize, 1), counter.count);
    try original.setDirty(false);
    try testing.expect(!input.base.isDirty());
    try testing.expectEqual(@as(usize, 2), counter.count);
    original.dispose();
    try testing.expect(input.base.disposed);
    try testing.expectEqual(@as(usize, 0), modified.on_did_change_capabilities.listenerCount());
}
