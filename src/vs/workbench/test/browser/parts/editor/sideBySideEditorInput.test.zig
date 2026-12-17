// Port of src/vs/workbench/test/browser/parts/editor/sideBySideEditorInput.test.ts.
// Terminal cases also check the lifetime of the joined UTF-8 name.
const std = @import("std");
const testing = std.testing;
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const SideBySideEditorInput = @import("../../../../common/editor/sideBySideEditorInput.zig").SideBySideEditorInput;
const Capabilities = @import("../../../../common/editor.zig").EditorInputCapabilities;

test "SideBySideEditorInput names the two sides" {
    var one = EditorInput.init(testing.allocator, "1");
    defer one.deinit();
    var two = EditorInput.init(testing.allocator, "2");
    defer two.deinit();
    one.name = "one";
    two.name = "two";
    const pair = try SideBySideEditorInput.init(testing.allocator, null, null, &two, &one);
    defer pair.destroy();
    const same = try SideBySideEditorInput.init(testing.allocator, null, null, &one, &one);
    defer same.destroy();
    try testing.expectEqualStrings("two - one", pair.base.getName());
    try testing.expectEqualStrings("one", same.base.getName());
    try testing.expect(pair.getPreferredName() == null);
    one.name = "new";
    one.description = "current";
    try one.fireLabel();
    try testing.expectEqualStrings("two - new", pair.base.getName());
    try testing.expectEqualStrings("new", same.base.getName());
    try testing.expectEqualStrings("current", same.base.getDescription(.LONG).?);
    two.name = "other";
    try two.fireLabel();
    try testing.expectEqualStrings("other - new", pair.base.getName());
}

fn increment(count: *usize) !void {
    count.* += 1;
}

test "SideBySideEditorInput forwards events and releases both listeners on disposal" {
    var primary = EditorInput.init(testing.allocator, "a");
    defer primary.deinit();
    var secondary = EditorInput.init(testing.allocator, "b");
    defer secondary.deinit();
    primary.capabilities = Capabilities.CanSplitInGroup;
    const pair = try SideBySideEditorInput.init(testing.allocator, "name", "desc", &secondary, &primary);
    defer pair.destroy();
    try testing.expectEqual(Capabilities.MultipleEditors, pair.base.capabilities);

    var labels: usize = 0;
    var capabilities: usize = 0;
    var dirty: usize = 0;
    _ = try pair.base.on_did_change_label.listenSignal(&labels, increment);
    _ = try pair.base.on_did_change_capabilities.listenSignal(&capabilities, increment);
    _ = try pair.base.on_did_change_dirty.listenSignal(&dirty, increment);
    try primary.setCapabilities(Capabilities.Readonly);
    try testing.expectEqual(1, capabilities);
    try secondary.setCapabilities(Capabilities.RequiresTrust | Capabilities.Singleton | Capabilities.ForceReveal);
    try testing.expectEqual(2, capabilities);
    try testing.expectEqual(Capabilities.Readonly | secondary.capabilities | Capabilities.MultipleEditors, pair.base.capabilities);
    try secondary.setDirty(true);
    try testing.expect(!pair.base.isDirty());
    try primary.setDirty(true);
    try testing.expect(pair.base.isDirty());
    try testing.expectEqual(1, dirty);
    try secondary.fireLabel();
    try primary.fireLabel();
    try testing.expectEqual(2, labels);
    try testing.expectEqualStrings("name", pair.base.getName());
    try testing.expectEqualStrings("desc", pair.base.getDescription(.SHORT).?);

    secondary.dispose();
    try testing.expect(pair.base.isDisposed());
    try testing.expect(!primary.isDisposed());
    try primary.fireLabel();
    try testing.expectEqual(2, labels);
}
