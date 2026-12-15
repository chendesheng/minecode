// Port of the SettingsEditor2 view harness in
// `src/vs/workbench/contrib/preferences/test/browser/settingsEditor2.test.ts`.
// The terminal view mounts its DOM under a test-owned `ui.Window`; the tests
// read the presented grid after `Window.paintFrame`.
const std = @import("std");
const ui = @import("ui");
const configuration = @import("../../../../../platform/configuration/common/configuration.zig");
const registry_mod = @import("../../../../../platform/configuration/common/configurationRegistry.zig");
const preferencesModels = @import("../../../../services/preferences/common/preferencesModels.zig");
const preferencesEditorInput = @import("../../../../services/preferences/common/preferencesEditorInput.zig");
const editor_service = @import("../../../../services/editor/common/editorService.zig");
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const editor_common = @import("../../../../common/editor.zig");
const event = @import("../../../../../base/common/event.zig");
const SettingsEditor2 = @import("../../browser/settingsEditor2.zig").SettingsEditor2;

const ConfigStub = struct {
    fn get(_: *anyopaque, _: []const u8) ?*const configuration.Value {
        return null;
    }

    fn inspect(_: *anyopaque, _: []const u8, _: configuration.Overrides) configuration.ConfigurationValue {
        return .{};
    }
};

const EditorStub = struct {
    fn pane(_: *anyopaque) ?editor_common.IVisibleEditorPane {
        return null;
    }
    fn active(_: *anyopaque) ?*EditorInput {
        return null;
    }
    fn open(_: *anyopaque, _: []const u8, _: editor_service.OpenOptions) !void {}
    fn requestOpen(_: *anyopaque, _: []const u8, _: editor_service.OpenOptions, _: editor_service.EditorTarget) !void {}
    fn getEditors(_: *anyopaque, allocator: std.mem.Allocator) ![]editor_service.IEditorIdentifier {
        return allocator.alloc(editor_service.IEditorIdentifier, 0);
    }
    fn replace(_: *anyopaque, _: []const editor_service.EditorReplacement, _: editor_common.GroupIdentifier) !void {}
};

fn rowText(allocator: std.mem.Allocator, window: *ui.Window, row: usize) ![]u8 {
    return window.grid().rowText(allocator, row);
}

fn containsAnyRow(allocator: std.mem.Allocator, window: *ui.Window, needle: []const u8) !bool {
    for (0..window.grid().rows) |row| {
        const text = try rowText(allocator, window, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, needle) != null) return true;
    }
    return false;
}

test "SettingsEditor2: mounted pane renders, scrolls and detaches through the owning window" {
    const allocator = std.testing.allocator;
    var registry = try registry_mod.ConfigurationRegistry.init(allocator);
    defer registry.deinit();

    var keys: [24][32]u8 = undefined;
    var descriptions: [24][48]u8 = undefined;
    var properties: [24]registry_mod.PropertySchema = undefined;
    for (&properties, 0..) |*property, index| {
        const key = std.fmt.bufPrint(&keys[index], "editor.setting{d}", .{index}) catch unreachable;
        const description = std.fmt.bufPrint(&descriptions[index], "Controls setting number {d}.", .{index}) catch unreachable;
        property.* = .{
            .key = key,
            .value_type = "number",
            .default = .{ .integer = @intCast(index) },
            .description = description,
        };
    }
    try registry.registerConfigurationNode(.{
        .id = "editor",
        .title = "Text Editor",
        .order = 1,
        .properties = &properties,
    });

    const defaults = try preferencesModels.DefaultSettings.init(allocator, registry);
    defer defaults.deinit();
    const model = try preferencesModels.Settings2EditorModel.init(allocator, defaults, false);
    defer model.deinit();

    var config_context: u8 = 0;
    const config_api = configuration.IConfigurationService{
        .context = &config_context,
        .get_value = ConfigStub.get,
        .inspect_fn = ConfigStub.inspect,
    };

    var on_active_change = event.Emitter(?*EditorInput).init(allocator);
    defer on_active_change.deinit();
    var on_visible_change = event.Emitter(void).init(allocator);
    defer on_visible_change.deinit();
    var on_close = event.Emitter(editor_service.IEditorCloseEvent).init(allocator);
    defer on_close.deinit();
    var editor_context: u8 = 0;
    const editors_api = editor_service.IEditorService{
        .context = &editor_context,
        .active_editor_pane_fn = EditorStub.pane,
        .active_editor_fn = EditorStub.active,
        .open_editor_fn = EditorStub.open,
        .request_open_editor = EditorStub.requestOpen,
        .get_editors = EditorStub.getEditors,
        .replace_editors = EditorStub.replace,
        .on_did_active_editor_change = &on_active_change,
        .on_did_visible_editors_change = &on_visible_change,
        .on_did_close_editor = &on_close,
    };

    const input = try preferencesEditorInput.SettingsEditor2Input.init(allocator, model, config_api, null, editors_api);
    defer input.deinit();

    var window = try ui.Window.init(allocator, .{ .cols = 60, .rows = 12 });
    defer window.deinit();
    const root = try window.document().createElement(.div);
    window.document().setRoot(root);

    const pane = try SettingsEditor2.init(allocator, std.testing.io, input, null);
    var disposed = false;
    defer if (!disposed) pane.deinit();
    try pane.mount(root);
    try pane.paint(0, 0, 60, 12);
    try window.paintFrame();

    try std.testing.expect(try containsAnyRow(allocator, &window, "Search settings"));
    try std.testing.expect(try containsAnyRow(allocator, &window, "Text Editor"));
    try std.testing.expect(try containsAnyRow(allocator, &window, "Setting0"));

    // Search through the mounted search input; the deadline/search result is
    // flushed before the tree receives focus.
    try pane.search_box.setValue("setting");
    _ = try pane.handleKey(&.{ .key = .tab });
    try std.testing.expect(pane.searchFocused() == false);
    try std.testing.expect(pane.rows.items.len > 10);

    try pane.paint(0, 0, 60, 12);
    try window.paintFrame();
    const before_scroll = try rowText(allocator, &window, 2);
    defer allocator.free(before_scroll);
    for (0..3) |_| _ = try pane.handleKey(&.{ .key = .page_down });
    try std.testing.expect(pane.scroll_top > 0);
    try pane.paint(0, 0, 60, 12);
    try window.paintFrame();
    const after_scroll = try window.grid().rowText(allocator, 2);
    defer allocator.free(after_scroll);
    try std.testing.expect(!std.mem.eql(u8, before_scroll, after_scroll));

    // A width change rebuilds the row projection and repaints in place.
    try pane.paint(0, 0, 40, 12);
    try window.paintFrame();
    try std.testing.expectEqual(@as(usize, 40), pane.width);
    try std.testing.expect(try containsAnyRow(allocator, &window, "setting"));

    pane.deinit();
    disposed = true;
    try window.paintFrame();
    for (0..12) |row| {
        const text = try window.grid().rowText(allocator, row);
        defer allocator.free(text);
        try std.testing.expectEqual(@as(usize, 0), std.mem.trim(u8, text, " ").len);
    }
}
