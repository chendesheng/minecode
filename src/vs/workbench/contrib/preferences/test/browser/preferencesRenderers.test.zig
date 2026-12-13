// Port of src/vs/workbench/contrib/preferences/test/browser/preferencesRenderers.test.ts.
// The custom policy callback uses a fixture rather than the chat extension.
const std = @import("std");
const testing = std.testing;
const SettingsEditorModel = @import("../../../../services/preferences/common/preferencesModels.zig").SettingsEditorModel;
const UnsupportedSettingsRenderer = @import("../../browser/preferencesRenderers.zig").UnsupportedSettingsRenderer;
const WorkspaceContextService = @import("../../../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;
const configuration = @import("../../../../../platform/configuration/common/configuration.zig");
const Registry = @import("../../../../../platform/configuration/common/configurationRegistry.zig").ConfigurationRegistry;
const MarkerService = @import("../../../../../platform/markers/common/markerService.zig").MarkerService;
const markers = @import("../../../../../platform/markers/common/markers.zig");
const Document = @import("../../../../../editor/common/services/editorDocument.zig").EditorDocument;

const Config = struct {
    policy: ?std.json.Value = null,

    fn get(_: *anyopaque, _: []const u8) ?*const std.json.Value {
        return null;
    }

    fn inspect(ctx: *anyopaque, _: []const u8, _: configuration.Overrides) configuration.ConfigurationValue {
        const self: *Config = @ptrCast(@alignCast(ctx));
        return .{ .policy = if (self.policy) |*p| p else null };
    }

    fn interface(self: *Config) configuration.IConfigurationService {
        return .{ .context = self, .get_value = get, .inspect_fn = inspect };
    }

    fn describe(a: std.mem.Allocator, policy: std.json.Value, saved: std.json.Value) !?[]const u8 {
        return try std.fmt.allocPrint(a, "Policy {s}, saved {s}", .{ policy.string, saved.string });
    }
};

test "Settings JSON policy descriptions: setting-specific and generic text, removal preserves saved value" {
    const a = testing.allocator;
    const workspace = try WorkspaceContextService.initEmpty(a, "test");
    defer workspace.deinit();
    var service = MarkerService.init(a);
    defer service.deinit();
    for ([_]bool{ true, false }) |custom| {
        const registry = try Registry.init(a);
        defer registry.deinit();
        try registry.registerConfiguration("test", &.{.{
            .key = "test.policyDescription",
            .value_type = "string",
            .policy = "TestPolicyDescription",
            .policy_value_description = if (custom) Config.describe else null,
        }});
        const text = "{\n\t\"test.policyDescription\": \"gemini\"\n}";
        const document = try Document.createFromText(a, testing.io, "settings.json", text, null);
        defer document.release();
        const settings = try SettingsEditorModel.init(a, document.model, registry, .USER_LOCAL, false);
        defer settings.deinit();
        var config = Config{ .policy = .{ .string = "opus" } };
        var renderer = UnsupportedSettingsRenderer{ .settings = settings, .configuration_service = config.interface(), .marker_service = &service, .trust = .{ .io = testing.io, .workspace = workspace } };
        try renderer.render();
        const managed = try service.read(a, .{ .owner = UnsupportedSettingsRenderer.owner });
        defer a.free(managed);
        try testing.expectEqual(1, managed.len);
        try testing.expectEqualStrings(if (custom) "Policy opus, saved gemini" else "This setting cannot be applied because it is configured in the system policy.", managed[0].message);
        try testing.expectEqual(markers.MarkerSeverity.Hint, managed[0].severity);
        try testing.expectEqualSlices(u32, &.{markers.MarkerTag.unnecessary}, managed[0].tags);
        config.policy = null;
        try renderer.render();
        const removed = try service.read(a, .{ .owner = UnsupportedSettingsRenderer.owner });
        defer a.free(removed);
        try testing.expectEqual(0, removed.len);
        const saved = try document.model.getValue(.TextDefined, false);
        defer saved.deinit();
        try testing.expectEqualStrings(text, saved.items);
    }
}

test "Settings JSON ranges and scopes: JSONC, nested objects, language overrides and workspace settings" {
    const a = testing.allocator;
    const workspace = try WorkspaceContextService.initEmpty(a, "test");
    defer workspace.deinit();
    var service = MarkerService.init(a);
    defer service.deinit();
    const registry = try Registry.init(a);
    defer registry.deinit();
    try registry.registerConfiguration("test", &.{
        .{ .key = "lang", .scope = .LANGUAGE_OVERRIDABLE },
        .{ .key = "win", .scope = .WINDOW },
        .{ .key = "app", .scope = .APPLICATION_MACHINE },
        .{ .key = "preview", .tags = &.{ "experimental", "preview" } },
    });
    const text =
        \\{"folders": [], "bad": {}, "settings": {
        \\  // "comment": 1
        \\  "lang": {"nested":true}, "missing": [
        \\    {"another":2}],
        \\  "[zig][go]": {"lang": true, "win": true, "missing": 42},
        \\  "win": true, "app": 1, "mcp": {}, "preview": true,
        \\}}
    ;
    const document = try Document.createFromText(a, testing.io, "test.code-workspace", text, null);
    defer document.release();
    const settings = try SettingsEditorModel.init(a, document.model, registry, .WORKSPACE, true);
    defer settings.deinit();
    var config = Config{};
    var renderer = UnsupportedSettingsRenderer{ .settings = settings, .configuration_service = config.interface(), .marker_service = &service, .trust = .{ .io = testing.io, .workspace = workspace } };
    try renderer.render();
    const result = try service.read(a, .{ .owner = UnsupportedSettingsRenderer.owner });
    defer a.free(result);
    try testing.expectEqual(5, result.len);
    try testing.expectEqual(3, result[0].start_line_number);
    try testing.expectEqual(28, result[0].start_column);
    try testing.expectEqual(4, result[0].end_line_number);
    try testing.expectEqual(19, result[0].end_column);
    try testing.expect(std.mem.indexOf(u8, result[1].message, "language override") != null);
    try testing.expectEqualStrings("Unknown Configuration Setting", result[2].message);
    try testing.expect(std.mem.indexOf(u8, result[3].message, "application scope") != null);
    try testing.expect(std.mem.startsWith(u8, result[4].message, "Preview setting"));
    try testing.expectEqual(0, result[4].tags.len);
    var outer = @import("../../browser/preferencesRenderers.zig").WorkspaceConfigurationRenderer{ .settings = settings, .marker_service = &service };
    try outer.render();
    const unsupported = try service.read(a, .{ .owner = "WorkspaceConfigurationRenderer" });
    defer a.free(unsupported);
    try testing.expectEqual(1, unsupported.len);
    try testing.expectEqualStrings("Unsupported Property", unsupported[0].message);
    try testing.expectEqual(1, unsupported[0].start_line_number);
    try testing.expectEqual(0, service.getStatistics().warnings);
}
