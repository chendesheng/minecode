// Port of `src/vs/workbench/services/editor/test/browser/editorResolverService.test.ts`.
//
// Covers glob matching, `getEditorMatches` priority/association resolution,
// untitled language extension derivation, diff editor filtering and
// `setDefaultEditor` persistence semantics.

const std = @import("std");
const configuration = @import("../../../../../platform/configuration/common/configuration.zig");
const DEFAULT_EDITOR_ASSOCIATION = @import("../../../../common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;
const common = @import("../../common/editorResolverService.zig");
const impl = @import("../../browser/editorResolverService.zig");
const EditorResolverService = impl.EditorResolverService;
const RegisteredEditorPriority = common.RegisteredEditorPriority;
const EditorMatchRuleSource = common.EditorMatchRuleSource;

const TestConfiguration = struct {
    arena: std.heap.ArenaAllocator,
    default_associations: ?std.json.Value = null,
    user_associations: ?std.json.Value = null,
    workspace_associations: ?std.json.Value = null,
    update_count: usize = 0,

    fn init(allocator: std.mem.Allocator) TestConfiguration {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    fn deinit(self: *TestConfiguration) void {
        self.arena.deinit();
    }

    fn setUser(self: *TestConfiguration, pairs: []const struct { []const u8, []const u8 }) !void {
        const a = self.arena.allocator();
        var map: std.json.ObjectMap = .empty;
        for (pairs) |pair| {
            try map.put(a, try a.dupe(u8, pair[0]), .{ .string = try a.dupe(u8, pair[1]) });
        }
        self.user_associations = .{ .object = map };
    }

    fn setWorkspace(self: *TestConfiguration, pairs: []const struct { []const u8, []const u8 }) !void {
        const a = self.arena.allocator();
        var map: std.json.ObjectMap = .empty;
        for (pairs) |pair| {
            try map.put(a, try a.dupe(u8, pair[0]), .{ .string = try a.dupe(u8, pair[1]) });
        }
        self.workspace_associations = .{ .object = map };
    }

    fn setDefault(self: *TestConfiguration, pairs: []const struct { []const u8, []const u8 }) !void {
        const a = self.arena.allocator();
        var map: std.json.ObjectMap = .empty;
        for (pairs) |pair| {
            try map.put(a, try a.dupe(u8, pair[0]), .{ .string = try a.dupe(u8, pair[1]) });
        }
        self.default_associations = .{ .object = map };
    }

    fn interface(self: *TestConfiguration) configuration.IConfigurationService {
        return .{
            .context = self,
            .get_value = getValue,
            .inspect_fn = inspect,
            .update_resource_value = updateResourceValue,
        };
    }

    fn getValue(ctx: *anyopaque, key: []const u8) ?*const configuration.Value {
        const self: *TestConfiguration = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, key, common.editors_associations_setting_id)) return null;
        if (self.workspace_associations) |*v| return v;
        if (self.user_associations) |*v| return v;
        if (self.default_associations) |*v| return v;
        return null;
    }

    fn inspect(ctx: *anyopaque, key: []const u8, _: configuration.Overrides) configuration.ConfigurationValue {
        const self: *TestConfiguration = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, key, common.editors_associations_setting_id)) return .{};
        return .{
            .default = if (self.default_associations) |*v| v else null,
            .user = if (self.user_associations) |*v| v else null,
            .workspace = if (self.workspace_associations) |*v| v else null,
        };
    }

    fn updateResourceValue(
        ctx: *anyopaque,
        key: []const u8,
        value: ?configuration.Value,
        _: configuration.Overrides,
        _: ?configuration.ConfigurationTarget,
    ) !void {
        const self: *TestConfiguration = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, key, common.editors_associations_setting_id)) return;
        self.update_count += 1;
        if (value) |v| {
            const a = self.arena.allocator();
            self.user_associations = try configuration.cloneValue(a, v);
        } else {
            self.user_associations = null;
        }
    }
};

test "globMatchesResource matches extension, brace, path and excludes internal schemes" {
    const allocator = std.testing.allocator;
    try std.testing.expect(common.globMatchesResource(allocator, "*.md", "/workspace/README.md"));
    try std.testing.expect(common.globMatchesResource(allocator, "*.md", "/workspace/README.MD"));
    try std.testing.expect(common.globMatchesResource(allocator, "*.{md,markdown,mdtxt}", "/workspace/notes.markdown"));
    try std.testing.expect(!common.globMatchesResource(allocator, "*.{md,markdown}", "/workspace/notes.txt"));
    try std.testing.expect(common.globMatchesResource(allocator, "**/docs/*.md", "/workspace/docs/guide.md"));
    try std.testing.expect(!common.globMatchesResource(allocator, "*.md", "vscode-settings:/settings.md"));
    try std.testing.expect(!common.globMatchesResource(allocator, "*.md", "extension:/readme.md"));
}

test "getEditorMatches derives the default rule and sorts matches by priority" {
    const allocator = std.testing.allocator;
    var config = TestConfiguration.init(allocator);
    defer config.deinit();

    var service = EditorResolverService.init(allocator, config.interface(), null);
    defer service.deinit();

    const default_reg = try service.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer default_reg.dispose();

    const comp_reg = try service.registerEditor("*.component.html", .{
        .id = "test.componentEditor",
        .label = "Component Editor",
        .priority = common.toRegisteredEditorPriorityInfo(.default),
    }, .{}, true);
    defer comp_reg.dispose();

    const md_reg = try service.registerEditor("*.{md,markdown}", .{
        .id = "vscode.markdown.preview.editor",
        .label = "Markdown Preview",
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer md_reg.dispose();

    {
        var matches = try service.getEditorMatches(allocator, "/workspace/example.component.html", .{});
        defer matches.deinit();
        try std.testing.expectEqualStrings("test.componentEditor", matches.defaultRule().editor.id);
        try std.testing.expectEqualStrings("*.component.html", matches.defaultRule().association_pattern);
        try std.testing.expectEqual(EditorMatchRuleSource.editor_registration, matches.defaultRule().source);
    }

    {
        var matches = try service.getEditorMatches(allocator, "/workspace/README.md", .{});
        defer matches.deinit();
        try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, matches.defaultRule().editor.id);
        try std.testing.expectEqualStrings("*.md", matches.defaultRule().association_pattern);
        try std.testing.expectEqual(@as(usize, 2), matches.matches.len);
        try std.testing.expectEqualStrings("vscode.markdown.preview.editor", matches.matches[1].editor.id);
    }

    {
        var diff_matches = try service.getEditorMatches(allocator, "/workspace/README.md", .{ .is_diff_editor = true });
        defer diff_matches.deinit();
        try std.testing.expectEqual(@as(usize, 1), diff_matches.matches.len);
        try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, diff_matches.matches[0].editor.id);
    }
}

test "getEditorMatches matches untitled resources by the extension of their language" {
    const allocator = std.testing.allocator;
    var config = TestConfiguration.init(allocator);
    defer config.deinit();

    const Resolver = @import("../../../textmodelResolver/common/textModelResolverService.zig").TextModelResolverService;
    const Untitled = @import("../../../untitled/common/untitledTextEditorService.zig").UntitledTextEditorService;
    var window: @import("../../../../../base/common/windowDispatch.zig").Queue = .{ .io = std.testing.io };
    var models = Resolver.init(allocator, std.testing.io, &window);
    defer models.deinit();
    var untitled: Untitled = .{};
    var markdown = try untitled.create(allocator, models.interface(), "", "testMarkdown");
    defer markdown.dispose();
    var search = try untitled.create(allocator, models.interface(), "", "testSearch");
    defer search.dispose();
    var readme = try models.interface().createModelFromText(try std.Uri.parse("untitled:/repo/README"), "/repo/README", "", "testMarkdown", false);
    defer readme.dispose();
    for ([_]@TypeOf(markdown){ markdown, readme }) |ref| {
        try Resolver.documentOf(ref).language_service.registerLanguage(.{ .id = "testMarkdown", .extensions = &.{ ".tmd", ".other" } });
    }
    try Resolver.documentOf(search).language_service.registerLanguage(.{ .id = "testSearch", .extensions = &.{".tsearch"} });

    var service = EditorResolverService.init(allocator, config.interface(), models.modelService());
    defer service.deinit();
    const md_reg = try service.registerEditor("*.tmd", .{
        .id = "test.markdownEditor",
        .label = "Test Markdown Editor",
        .priority = common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer md_reg.dispose();
    const readme_reg = try service.registerEditor("README", .{
        .id = "test.readmeEditor",
        .label = "Test Readme Editor",
        .priority = common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer readme_reg.dispose();
    const search_reg = try service.registerEditor("*.tsearch", .{
        .id = "test.searchEditor",
        .label = "Test Search Editor",
        .priority = common.toRegisteredEditorPriorityInfo(.default),
    }, .{ .can_support_resource = struct {
        fn supports(_: ?*anyopaque, resource: []const u8) bool {
            return std.mem.eql(u8, common.extnameAny(resource), ".tsearch");
        }
    }.supports }, false);
    defer search_reg.dispose();

    const Case = struct { resource: []const u8, pattern: []const u8, option: ?[]const u8 };
    for ([_]Case{
        .{ .resource = "untitled:/Untitled-1", .pattern = "*.tmd", .option = "test.markdownEditor" },
        .{ .resource = "untitled:/Untitled-2", .pattern = "*.tsearch", .option = null },
        .{ .resource = "untitled:/repo/README", .pattern = "*", .option = "test.readmeEditor" },
        .{ .resource = "untitled:/Untitled-42", .pattern = "*", .option = null },
    }) |case| {
        var matches = try service.getEditorMatches(allocator, case.resource, .{});
        defer matches.deinit();
        try std.testing.expectEqualStrings(case.pattern, matches.defaultRule().association_pattern);
        try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, matches.matches[0].editor.id);
        try std.testing.expectEqual(@as(usize, if (case.option != null) 2 else 1), matches.matches.len);
        if (case.option) |id| try std.testing.expectEqualStrings(id, matches.matches[1].editor.id);
    }

    try service.setDefaultEditor("untitled:/Untitled-1", "test.markdownEditor", false);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const associations = try service.getAllUserAssociations(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), associations.len);
    try std.testing.expectEqualStrings("*.tmd", associations[0].filename_pattern.?);
    try std.testing.expectEqualStrings("test.markdownEditor", associations[0].view_type);
}

test "setDefaultEditor removes the association when restoring the natural registered default" {
    const allocator = std.testing.allocator;
    var config = TestConfiguration.init(allocator);
    defer config.deinit();
    try config.setUser(&.{.{ "*.component.html", DEFAULT_EDITOR_ASSOCIATION.id }});

    var service = EditorResolverService.init(allocator, config.interface(), null);
    defer service.deinit();

    const default_reg = try service.registerEditor("*", .{
        .id = DEFAULT_EDITOR_ASSOCIATION.id,
        .label = DEFAULT_EDITOR_ASSOCIATION.display_name,
        .priority = common.toRegisteredEditorPriorityInfo(.builtin),
    }, .{}, true);
    defer default_reg.dispose();

    const comp_reg = try service.registerEditor("*.component.html", .{
        .id = "test.componentEditor",
        .label = "Component Editor",
        .priority = common.toRegisteredEditorPriorityInfo(.default),
    }, .{}, true);
    defer comp_reg.dispose();

    const resource = "/workspace/example.component.html";
    try service.setDefaultEditor(resource, "test.componentEditor", false);
    try service.setDefaultEditor(resource, "test.componentEditor", false);

    var assoc_arena = std.heap.ArenaAllocator.init(allocator);
    defer assoc_arena.deinit();
    const associations = try service.getAllUserAssociations(assoc_arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), associations.len);
    try std.testing.expectEqual(@as(usize, 1), config.update_count);

    var matches = try service.getEditorMatches(allocator, resource, .{});
    defer matches.deinit();
    try std.testing.expectEqualStrings("test.componentEditor", matches.defaultRule().editor.id);
}

test "setDefaultEditor retains the association when a broader rule masks the natural default" {
    const allocator = std.testing.allocator;
    var config = TestConfiguration.init(allocator);
    defer config.deinit();
    try config.setUser(&.{
        .{ "*.html", DEFAULT_EDITOR_ASSOCIATION.id },
        .{ "*.component.html", DEFAULT_EDITOR_ASSOCIATION.id },
    });

    var service = EditorResolverService.init(allocator, config.interface(), null);
    defer service.deinit();

    const comp_reg = try service.registerEditor("*.component.html", .{
        .id = "test.componentEditor",
        .label = "Component Editor",
        .priority = common.toRegisteredEditorPriorityInfo(.default),
    }, .{}, true);
    defer comp_reg.dispose();

    const resource = "/workspace/example.component.html";
    try service.setDefaultEditor(resource, "test.componentEditor", false);

    var matches = try service.getEditorMatches(allocator, resource, .{});
    defer matches.deinit();
    try std.testing.expectEqualStrings("test.componentEditor", matches.defaultRule().editor.id);
}

test "setDefaultEditor retains the association supplied by the default configuration layer" {
    const allocator = std.testing.allocator;
    var config = TestConfiguration.init(allocator);
    defer config.deinit();
    try config.setDefault(&.{.{ "*.component.html", DEFAULT_EDITOR_ASSOCIATION.id }});

    var service = EditorResolverService.init(allocator, config.interface(), null);
    defer service.deinit();

    const comp_reg = try service.registerEditor("*.component.html", .{
        .id = "test.componentEditor",
        .label = "Component Editor",
        .priority = common.toRegisteredEditorPriorityInfo(.default),
    }, .{}, true);
    defer comp_reg.dispose();

    const resource = "/workspace/example.component.html";
    try service.setDefaultEditor(resource, "test.componentEditor", false);

    var matches = try service.getEditorMatches(allocator, resource, .{});
    defer matches.deinit();
    try std.testing.expectEqualStrings("test.componentEditor", matches.defaultRule().editor.id);
}

test "setDefaultEditor sets and clears *.md association for markdown preview" {
    const allocator = std.testing.allocator;
    var config = TestConfiguration.init(allocator);
    defer config.deinit();

    var service = EditorResolverService.init(allocator, config.interface(), null);
    defer service.deinit();

    const md_reg = try service.registerEditor("*.{md,markdown}", .{
        .id = "vscode.markdown.preview.editor",
        .label = "Markdown Preview",
        .detail = DEFAULT_EDITOR_ASSOCIATION.provider_display_name,
        .priority = common.toRegisteredEditorPriorityInfo(.option),
    }, .{}, false);
    defer md_reg.dispose();

    const resource = "/workspace/README.md";
    try service.setDefaultEditor(resource, "vscode.markdown.preview.editor", false);
    {
        var matches = try service.getEditorMatches(allocator, resource, .{});
        defer matches.deinit();
        try std.testing.expectEqualStrings("vscode.markdown.preview.editor", matches.defaultRule().editor.id);
        try std.testing.expectEqual(EditorMatchRuleSource.user_association, matches.defaultRule().source);
        try std.testing.expectEqualStrings("*.md", matches.defaultRule().association_pattern);
    }

    try service.setDefaultEditor(resource, DEFAULT_EDITOR_ASSOCIATION.id, false);
    {
        var matches = try service.getEditorMatches(allocator, resource, .{});
        defer matches.deinit();
        try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, matches.defaultRule().editor.id);
        var assoc_arena = std.heap.ArenaAllocator.init(allocator);
        defer assoc_arena.deinit();
        const associations = try service.getAllUserAssociations(assoc_arena.allocator());
        try std.testing.expectEqual(@as(usize, 0), associations.len);
    }
}

test "resolve text editor uses the registered provider for both directions until disposal" {
    const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
    const Provider = struct {
        calls: usize = 0,
        fn resolve(ctx: ?*anyopaque, group: u32, input: *EditorInput, custom: bool) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            try std.testing.expectEqual(7, group);
            try std.testing.expectEqual(self.calls == 0, custom);
            input.editor_id = if (custom) "test.editor" else DEFAULT_EDITOR_ASSOCIATION.id;
            self.calls += 1;
        }
    };
    const allocator = std.testing.allocator;
    var config = TestConfiguration.init(allocator);
    defer config.deinit();
    var service = EditorResolverService.init(allocator, config.interface(), null);
    defer service.deinit();
    var input = EditorInput.init(allocator, "text");
    defer input.deinit();
    input.resource = "/test.md";
    var provider = Provider{};
    const api = service.interface();
    {
        const registration = try api.registerEditor("*.md", .{
            .id = "test.editor",
            .label = "Test",
            .priority = common.toRegisteredEditorPriorityInfo(.option),
        }, .{ .context = &provider, .resolve_custom_text_editor = Provider.resolve }, false);
        defer registration.dispose();
        try api.resolveTextEditor(7, &input, "unknown");
        try api.resolveTextEditor(7, &input, "test.editor");
        try api.resolveTextEditor(7, &input, DEFAULT_EDITOR_ASSOCIATION.id);
        try std.testing.expectEqualStrings(DEFAULT_EDITOR_ASSOCIATION.id, input.editor_id.?);
    }
    try api.resolveTextEditor(7, &input, "test.editor");
    try std.testing.expectEqual(2, provider.calls);
}
