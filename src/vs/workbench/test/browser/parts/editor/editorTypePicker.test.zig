// Port of `src/vs/workbench/test/browser/parts/editor/editorTypePicker.test.ts`.

const std = @import("std");
const actions_mod = @import("../../../../../base/common/actions.zig");
const SubmenuAction = actions_mod.SubmenuAction;
const DEFAULT_EDITOR_ASSOCIATION = @import("../../../../common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;
const picker = @import("../../../../browser/parts/editor/editorTypePicker.zig");
const resolver_common = @import("../../../../services/editor/common/editorResolverService.zig");
const EditorResolverService = @import("../../../../services/editor/browser/editorResolverService.zig").EditorResolverService;
const configuration = @import("../../../../../platform/configuration/common/configuration.zig");

const EmptyConfig = struct {
    user_associations: ?std.json.Value = null,
    arena: std.heap.ArenaAllocator,

    fn init(allocator: std.mem.Allocator) EmptyConfig {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }
    fn deinit(self: *EmptyConfig) void {
        self.arena.deinit();
    }
    fn interface(self: *EmptyConfig) configuration.IConfigurationService {
        return .{
            .context = self,
            .get_value = getValue,
            .inspect_fn = inspect,
            .update_resource_value = updateResourceValue,
        };
    }
    fn getValue(ctx: *anyopaque, key: []const u8) ?*const configuration.Value {
        const self: *EmptyConfig = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, key, resolver_common.editors_associations_setting_id)) {
            if (self.user_associations) |*v| return v;
        }
        return null;
    }
    fn inspect(ctx: *anyopaque, key: []const u8, _: configuration.Overrides) configuration.ConfigurationValue {
        const self: *EmptyConfig = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, key, resolver_common.editors_associations_setting_id)) {
            return .{ .user = if (self.user_associations) |*v| v else null };
        }
        return .{};
    }
    fn updateResourceValue(
        ctx: *anyopaque,
        key: []const u8,
        value: ?configuration.Value,
        _: configuration.Overrides,
        _: ?configuration.ConfigurationTarget,
    ) !void {
        const self: *EmptyConfig = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, key, resolver_common.editors_associations_setting_id)) return;
        self.user_associations = if (value) |v| try configuration.cloneValue(self.arena.allocator(), v) else null;
    }
};

test "editorTypePicker: inline custom diff editor is classified as a diff editor" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r1 = try service.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer r1.dispose();

    const r2 = try service.registerEditor("*.md", .{
        .id = "test.markdownEditor",
        .label = "Markdown Editor",
        .priority = .{ .editor = .option, .diff = .explicit, .merge = .option },
    }, .{}, true);
    defer r2.dispose();

    var available = (try picker.getAvailableEditorTypes(allocator, .{
        .resource = "/modified/test.md",
        .editor_id = "test.markdownEditor",
        .is_diff_editor = true,
        .original_resource = "/original/test.md",
        .modified_resource = "/modified/test.md",
    }, service.interface(), &.{})).?;
    defer available.deinit();

    try std.testing.expect(available.is_diff_editor);
    try std.testing.expectEqualStrings("/original/test.md", available.original_resource.?);
    try std.testing.expectEqualStrings("/modified/test.md", available.modified_resource.?);
    try std.testing.expectEqualStrings("test.markdownEditor", available.current_id);
    try std.testing.expectEqual(@as(usize, 2), available.editors.len);
}

test "editorTypePicker: hidden editor types are omitted unless currently active" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r1 = try service.registerEditor("*.md", .{
        .id = "test.markdownEditor",
        .label = "Markdown Editor",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer r1.dispose();
    const r2 = try service.registerEditor("*.md", .{
        .id = "vscode.markdown.preview.editor",
        .label = "Markdown Preview",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer r2.dispose();

    const hidden = [_][]const u8{"vscode.markdown.preview.editor"};
    {
        var available = (try picker.getAvailableEditorTypes(allocator, .{
            .resource = "/workspace/test.md",
            .editor_id = "test.markdownEditor",
        }, service.interface(), &hidden)).?;
        defer available.deinit();
        try std.testing.expectEqual(@as(usize, 2), available.editors.len);
        try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, available.editors[0].id);
        try std.testing.expectEqualStrings("test.markdownEditor", available.editors[1].id);
    }
    {
        var available = (try picker.getAvailableEditorTypes(allocator, .{
            .resource = "/workspace/test.md",
            .editor_id = "vscode.markdown.preview.editor",
        }, service.interface(), &hidden)).?;
        defer available.deinit();
        try std.testing.expectEqual(@as(usize, 3), available.editors.len);
    }
}

test "editorTypePicker: exclusive matches suppress the editor type picker" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r1 = try service.registerEditor("*.hex", .{
        .id = "test.hexEditor",
        .label = "Hex Editor",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.exclusive),
    }, .{}, false);
    defer r1.dispose();

    const available = try picker.getAvailableEditorTypes(allocator, .{
        .resource = "/workspace/test.hex",
        .editor_id = "test.hexEditor",
    }, service.interface(), &.{});
    try std.testing.expect(available == null);
}

test "editorTypePicker: untitled files in a custom editor only offer other editors while their text model exists" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r0 = try service.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer r0.dispose();
    const r1 = try service.registerEditor("*.png", .{
        .id = "test.imagePreview",
        .label = "Image Preview",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.default),
    }, .{}, false);
    defer r1.dispose();

    try std.testing.expect((try picker.getAvailableEditorTypes(allocator, .{
        .resource = "untitled:example.png",
        .editor_id = "test.imagePreview",
        .is_untitled = true,
        .has_text_model = false,
    }, service.interface(), &.{})) == null);

    var with_model = (try picker.getAvailableEditorTypes(allocator, .{
        .resource = "untitled:example.png",
        .editor_id = "test.imagePreview",
        .is_untitled = true,
        .has_text_model = true,
    }, service.interface(), &.{})).?;
    defer with_model.deinit();
    try std.testing.expectEqual(@as(usize, 2), with_model.editors.len);
}

test "editorTypePicker: unconfigured universal optional matches only make the picker visible while active" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r1 = try service.registerEditor("*", .{
        .id = "test.universalPreview",
        .label = "Universal Preview",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer r1.dispose();

    try std.testing.expect((try picker.getAvailableEditorTypes(allocator, .{
        .resource = "/workspace/test.md",
        .editor_id = DEFAULT_EDITOR_ASSOCIATION.id,
    }, service.interface(), &.{})) == null);

    var active = (try picker.getAvailableEditorTypes(allocator, .{
        .resource = "/workspace/test.md",
        .editor_id = "test.universalPreview",
    }, service.interface(), &.{})).?;
    defer active.deinit();
    try std.testing.expectEqual(@as(usize, 2), active.editors.len);
}

test "editorTypePicker: set default uses effective default scope, omits Built-in detail and supports open to side" {
    const allocator = std.testing.allocator;
    var cfg = EmptyConfig.init(allocator);
    defer cfg.deinit();
    var service = EditorResolverService.init(allocator, cfg.interface(), null);
    defer service.deinit();

    const r0 = try service.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer r0.dispose();
    const r1 = try service.registerEditor("*.component.html", .{
        .id = "test.componentEditor",
        .label = "Component Editor",
        .detail = "Extension",
        .priority = resolver_common.toRegisteredEditorPriorityInfo(.default),
    }, .{}, false);
    defer r1.dispose();

    const resource = "/workspace/example.component.html";
    var available = (try picker.getAvailableEditorTypes(allocator, .{
        .resource = resource,
        .editor_id = DEFAULT_EDITOR_ASSOCIATION.id,
    }, service.interface(), &.{})).?;
    defer available.deinit();

    const Recorder = struct {
        reopened: ?[]const u8 = null,
        side_opened: ?[]const u8 = null,
        default_set: ?[]const u8 = null,
        resolver: resolver_common.IEditorResolverService,

        fn reopen(ctx: *anyopaque, editor_id: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reopened = editor_id;
        }
        fn openToSide(ctx: *anyopaque, editor_id: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.side_opened = editor_id;
        }
        fn setDefault(ctx: *anyopaque, res: []const u8, editor_id: []const u8, is_diff: bool) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.default_set = editor_id;
            try self.resolver.setDefaultEditor(res, editor_id, is_diff);
        }
    };
    var recorder = Recorder{ .resolver = service.interface() };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const actions = try picker.createEditorTypeActions(arena.allocator(), &available, true, true, .{
        .context = &recorder,
        .reopen_active_editor_with = Recorder.reopen,
        .open_to_side = Recorder.openToSide,
        .set_default_editor = Recorder.setDefault,
    });

    // Sorted by priority descending: Component Editor (.default, rank 4) before Text Editor (.builtin, rank 3).
    try std.testing.expectEqualStrings("Component Editor - Extension", actions[0].label());
    try std.testing.expectEqual(@as(?bool, false), actions[0].checked());
    try std.testing.expectEqualStrings("Component Editor - Extension (Open to the Side)", actions[0].alt.?.label());
    try std.testing.expectEqualStrings("Text Editor", actions[1].label());
    try std.testing.expectEqual(@as(?bool, true), actions[1].checked());
    // Current singleton editor has no side-open alternative.
    try std.testing.expect(actions[1].alt == null);

    const submenu = SubmenuAction.from(actions[3]).?;
    try std.testing.expectEqualStrings("Set Default for '*.component.html'", submenu.label);
    try std.testing.expectEqual(@as(?bool, true), submenu.actions[0].checked());
    try std.testing.expectEqual(@as(?bool, false), submenu.actions[1].checked());

    try submenu.actions[1].execute(null);
    try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, recorder.default_set.?);
    try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, recorder.reopened.?);

    try actions[0].alt.?.execute(null);
    try std.testing.expectEqualStrings("test.componentEditor", recorder.side_opened.?);
}
