// Port of the editable and default settings models in
// `src/vs/workbench/services/preferences/common/preferencesModels.ts`.
//
// The browser model parses the generated `defaultSettings.json` text and keeps
// text ranges for the JSON editor. The terminal builds the same groups straight
// from `IConfigurationRegistry.getConfigurationProperties()` (the registry is
// the authoritative catalog) and omits the text ranges; the JSON-side models
// port the content parser separately. Group ordering, section merging,
// description splitting, enum/array/object metadata and scope rules follow the
// upstream `parseProperties`/`parseSetting` implementation.
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const registry_mod = @import("../../../../platform/configuration/common/configurationRegistry.zig");
const preferencesValidation = @import("./preferencesValidation.zig");
const preferences = @import("./preferences.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const ISetting = preferences.ISetting;
pub const ISettingsGroup = preferences.ISettingsGroup;
pub const ISettingsSection = preferences.ISettingsSection;
pub const SettingValueType = preferences.SettingValueType;

const TextModel = @import("../../../../editor/common/model/textModel.zig").TextModel;
const ContentChange = @import("../../../../editor/common/textModelEvents.zig").InternalModelContentChangeEvent;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const jsonc = @import("json_language_server").jsonc;

/// The JSON editor owns one unnamed group and section. Keep the source
/// ranges here, separate from the range-free catalog. The JSONC parser and
/// TextModel both use UTF-8 byte offsets, including the model's original EOL.
pub const SettingsEditorModel = struct {
    allocator: Allocator,
    model: *TextModel,
    registry: *registry_mod.ConfigurationRegistry,
    configuration_target: configuration.ConfigurationTarget,
    workspace_configuration: bool,
    arena: std.heap.ArenaAllocator,
    groups: ?[]const Group = null,
    configuration_groups: []const Group = &.{},
    on_did_change_groups: Emitter(void),
    content_listener: usize,

    pub const Setting = struct {
        key: []const u8,
        range: Range,
        value_range: Range,
        overrides: []const Setting = &.{},
    };
    pub const Section = struct { settings: []const Setting };
    pub const Group = struct { sections: []const Section };

    pub fn init(allocator: Allocator, model: *TextModel, registry: *registry_mod.ConfigurationRegistry, target: configuration.ConfigurationTarget, workspace_configuration: bool) !*SettingsEditorModel {
        const self = try allocator.create(SettingsEditorModel);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .model = model,
            .registry = registry,
            .configuration_target = target,
            .workspace_configuration = workspace_configuration,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .on_did_change_groups = .init(allocator),
            .content_listener = try model.onDidChangeContentWithContextId(self, contentChanged),
        };
        return self;
    }

    pub fn deinit(self: *SettingsEditorModel) void {
        self.model.removeDidChangeContentListener(self.content_listener);
        self.on_did_change_groups.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn contentChanged(_: ContentChange, self: *SettingsEditorModel) !void {
        self.groups = null;
        self.configuration_groups = &.{};
        _ = self.arena.reset(.free_all);
        try self.on_did_change_groups.fire({});
    }

    pub fn settingsGroups(self: *SettingsEditorModel) ![]const Group {
        if (self.groups == null) self.groups = try self.parse();
        return self.groups.?;
    }

    fn parse(self: *SettingsEditorModel) ![]const Group {
        const text = try self.model.getValue(.TextDefined, false);
        defer text.deinit();
        // parseTree is the vendored JSONC visitor with property/value spans.
        // Keep only settings and their language overrides after parsing.
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const root = try jsonc.parseTree(scratch.allocator(), text.items, null, .{}) orelse return &.{};
        if (root.type != .object) return &.{};
        var list: std.ArrayList(Setting) = .empty;
        if (self.workspace_configuration) {
            // WorkspaceConfigurationEditorModel also exposes the outer
            // properties separately to WorkspaceConfigurationRenderer.
            var outer: std.ArrayList(Setting) = .empty;
            try self.parseSettings(root, &outer, false);
            self.configuration_groups = try self.group(outer.items);
            for (root.children orelse &.{}) |property| {
                const pair = property.children orelse continue;
                if (pair.len == 2 and std.mem.eql(u8, pair[0].value.?.string, "settings"))
                    try self.parseSettings(pair[1], &list, true);
            }
        } else try self.parseSettings(root, &list, true);
        return self.group(list.items);
    }

    fn group(self: *SettingsEditorModel, entries: []const Setting) ![]const Group {
        if (entries.len == 0) return &.{};
        const sections = try self.arena.allocator().alloc(Section, 1);
        sections[0] = .{ .settings = entries };
        const groups = try self.arena.allocator().alloc(Group, 1);
        groups[0] = .{ .sections = sections };
        return groups;
    }

    fn parseSettings(self: *SettingsEditorModel, object: *const jsonc.Node, list: *std.ArrayList(Setting), allow_overrides: bool) Allocator.Error!void {
        if (object.type != .object) return;
        const arena = self.arena.allocator();
        for (object.children orelse &.{}) |property| {
            const pair = property.children orelse continue;
            if (pair.len != 2) continue; // The value is still being typed.
            const key = try arena.dupe(u8, pair[0].value.?.string);
            const value = pair[1];
            const start = self.model.getPositionAt(property.offset);
            const value_start = self.model.getPositionAt(value.offset);
            const end = self.model.getPositionAt(value.offset + value.length);
            var overrides: std.ArrayList(Setting) = .empty;
            if (allow_overrides and registry_mod.isOverrideProperty(key)) try self.parseSettings(value, &overrides, false);
            try list.append(arena, .{
                .key = key,
                .range = Range.init(start.lineNumber, start.column, end.lineNumber, end.column),
                .value_range = Range.init(value_start.lineNumber, value_start.column, end.lineNumber, end.column),
                .overrides = overrides.items,
            });
        }
    }

    pub fn settingValue(self: *SettingsEditorModel, arena: Allocator, setting: Setting) !std.json.Value {
        const text = try self.model.getValueInRange(setting.value_range, null);
        defer text.deinit();
        const stripped = try @import("../../../../platform/configuration/common/configurationModels.zig").stripJsonc(arena, text.items);
        return std.json.parseFromSliceLeaky(std.json.Value, arena, stripped, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .null,
        };
    }
};

pub const DefaultSettings = struct {
    allocator: Allocator,
    registry: *registry_mod.ConfigurationRegistry,
    configuration_service: ?configuration.IConfigurationService = null,
    arena: std.heap.ArenaAllocator,
    groups: []const ISettingsGroup = &.{},
    on_did_change: Emitter(void),

    pub fn init(allocator: Allocator, registry: *registry_mod.ConfigurationRegistry) !*DefaultSettings {
        const self = try allocator.create(DefaultSettings);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .registry = registry,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .on_did_change = Emitter(void).init(allocator),
        };
        try self.rebuild();
        return self;
    }

    /// Renders the registry-generated default settings as JSONC. Upstream
    /// serves this content at `vscode://schemas/settings/default` and uses it
    /// for the split default-settings editor. The terminal generation lives
    /// here so the settings pane and the JSON editor share one source.
    pub fn toJsonText(self: *DefaultSettings, allocator: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const writer = &out.writer;
        try writer.writeAll("{\n");
        var first = true;
        for (self.groups) |group| {
            for (group.sections) |section| {
                for (section.settings) |setting| {
                    if (!first) try writer.writeAll(",\n");
                    first = false;
                    if (setting.description.len > 0 and setting.description[0].len > 0) {
                        try writer.print("    // {s}\n", .{setting.description[0]});
                    }
                    const value = if (setting.value) |raw| raw.* else .null;
                    const rendered = try std.json.Stringify.valueAlloc(allocator, value, .{});
                    defer allocator.free(rendered);
                    try writer.print("    \"{s}\": {s}", .{ setting.key, rendered });
                }
            }
        }
        try writer.writeAll("\n}\n");
        return allocator.dupe(u8, out.written());
    }

    pub fn deinit(self: *DefaultSettings) void {
        self.arena.deinit();
        self.on_did_change.deinit();
        self.allocator.destroy(self);
    }

    pub fn rebuild(self: *DefaultSettings) !void {
        _ = self.arena.reset(.free_all);
        const arena = self.arena.allocator();
        var groups = std.array_list.Managed(GroupBuilder).init(arena);
        const ordered = try self.registry.getConfigurationPropertiesInOrder(arena);
        for (ordered) |entry| {
            const property = entry.property;
            const section_id = property.section_id orelse continue;
            const section_title = property.section_title orelse "";
            var group: ?*GroupBuilder = null;

            // Upstream matches a titled section by title and extension id
            // first, then an untitled section by id and extension id. The id
            // match adopts the title when it arrives later.
            if (section_title.len > 0) {
                for (groups.items) |*candidate| {
                    if (sameExtension(candidate.extension_id, property.extension_id) and
                        std.mem.eql(u8, candidate.title, section_title))
                    {
                        group = candidate;
                        break;
                    }
                }
            }
            if (group == null) {
                for (groups.items) |*candidate| {
                    if (candidate.title.len == 0 and
                        sameExtension(candidate.extension_id, property.extension_id) and
                        std.mem.eql(u8, candidate.id, section_id))
                    {
                        group = candidate;
                        if (section_title.len > 0) candidate.title = try arena.dupe(u8, section_title);
                        break;
                    }
                }
            }
            if (group == null) {
                try groups.append(.{
                    .id = try arena.dupe(u8, section_id),
                    .title = try arena.dupe(u8, section_title),
                    .order = property.section_order,
                    .extension_id = if (property.extension_id) |id| try arena.dupe(u8, id) else null,
                    .extension_display_name = if (property.extension_display_name) |name| try arena.dupe(u8, name) else null,
                    .settings = std.array_list.Managed(ISetting).init(arena),
                });
                group = &groups.items[groups.items.len - 1];
            }
            const setting = try parseSetting(arena, entry.key, property);
            try group.?.settings.append(setting);
        }

        support_sort.stable(GroupBuilder, groups.items, {}, struct {
            fn lessThan(_: void, a: GroupBuilder, b: GroupBuilder) bool {
                const a_order = a.order orelse std.math.maxInt(i64);
                const b_order = b.order orelse std.math.maxInt(i64);
                if (a_order != b_order) return a_order < b_order;
                return std.mem.lessThan(u8, a.title, b.title);
            }
        }.lessThan);

        const final = try arena.alloc(ISettingsGroup, groups.items.len);
        for (groups.items, final) |*group, *out| {
            support_sort.unstable(ISetting, group.settings.items, {}, struct {
                fn lessThan(_: void, a: ISetting, b: ISetting) bool {
                    return std.mem.lessThan(u8, a.key, b.key);
                }
            }.lessThan);
            out.* = .{
                .id = group.id,
                .title = group.title,
                .order = group.order,
                .extension_info = if (group.extension_id) |id| .{ .id = id, .display_name = group.extension_display_name } else null,
                .sections = blk: {
                    const sections = try arena.alloc(ISettingsSection, 1);
                    sections[0] = .{ .title = group.title, .settings = group.settings.items };
                    break :blk sections;
                },
            };
        }
        self.groups = final;
        self.on_did_change.fire({}) catch {};
    }

    pub fn getRegisteredGroups(self: *const DefaultSettings) []const ISettingsGroup {
        return self.groups;
    }

    const GroupBuilder = struct {
        id: []const u8,
        title: []const u8,
        order: ?i64,
        extension_id: ?[]const u8,
        extension_display_name: ?[]const u8,
        settings: std.array_list.Managed(ISetting),
    };

    fn sameExtension(a: ?[]const u8, b: ?[]const u8) bool {
        if (a == null and b == null) return true;
        if (a == null or b == null) return false;
        return std.mem.eql(u8, a.?, b.?);
    }
};

pub const Settings2EditorModel = struct {
    allocator: Allocator,
    defaults: *DefaultSettings,
    owns_defaults: bool,
    on_did_change_groups: Emitter(void),

    pub fn init(allocator: Allocator, defaults: *DefaultSettings, owns_defaults: bool) !*Settings2EditorModel {
        const self = try allocator.create(Settings2EditorModel);
        self.* = .{
            .allocator = allocator,
            .defaults = defaults,
            .owns_defaults = owns_defaults,
            .on_did_change_groups = Emitter(void).init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *Settings2EditorModel) void {
        self.on_did_change_groups.deinit();
        if (self.owns_defaults) self.defaults.deinit();
        self.allocator.destroy(self);
    }

    pub fn settingsGroups(self: *const Settings2EditorModel) []const ISettingsGroup {
        return self.defaults.getRegisteredGroups();
    }

    pub fn getSetting(self: *const Settings2EditorModel, key: []const u8) ?*const ISetting {
        for (self.settingsGroups()) |group| {
            for (group.sections) |section| {
                for (section.settings, 0..) |setting, index| {
                    if (std.mem.eql(u8, setting.key, key)) return &section.settings[index];
                }
            }
        }
        return null;
    }
};

fn parseSetting(arena: Allocator, key: []const u8, property: *const registry_mod.Property) !ISetting {
    const description_text = property.markdown_description orelse property.description orelse "";
    var description: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, description_text, '\n');
    while (lines.next()) |line| try description.append(arena, try arena.dupe(u8, line));

    const is_language_tag = key.len >= 2 and key[0] == '[' and key[key.len - 1] == ']';
    const nullable = hasType(property.value_types, "null");
    const multiline = if (property.edit_presentation) |value| std.mem.eql(u8, value, "multilineText") else false;
    var value_type = SettingValueType.fromSchema(property.value_type, property.enum_values != null, multiline, nullable);
    // Union values without an enum often need the existing JSON editor rather
    // than a control that would coerce a value to its first schema type.
    if (property.enum_values == null and property.value_types != null and property.value_types.?.len > 1 and
        !(nullable and property.value_types.?.len == 2)) value_type = .complex_object;
    if (value_type == .array) {
        if (property.items) |items| {
            if (items == .object and items.object.get("anyOf") != null) value_type = .complex_object;
        }
    }
    const all_keys_boolean = allKeysAreBoolean(property);
    const exclude = for ([_][]const u8{ "files.exclude", "search.exclude", "workbench.localHistory.exclude", "explorer.autoRevealExclude", "files.readonlyExclude", "files.watcherExclude" }) |id| {
        if (std.mem.eql(u8, key, id)) break true;
    } else false;
    if (exclude) {
        value_type = .exclude;
    } else if (std.mem.eql(u8, key, "files.readonlyInclude")) {
        value_type = .include;
    } else if (value_type == .object and (property.object_properties != null or property.pattern_properties != null)) {
        value_type = .complex_object;
    } else if (value_type == .object and all_keys_boolean) {
        value_type = .boolean_object;
    }
    const array_item_type = if (property.enum_values) |_| @as(?[]const u8, "enum") else if (std.mem.eql(u8, property.value_type, "array")) blk: {
        const items = property.items orelse break :blk null;
        if (items != .object) break :blk null;
        if (items.object.get("enum") != null) break :blk "enum";
        const item_type = items.object.get("type") orelse break :blk null;
        if (item_type != .string) break :blk null;
        break :blk try arena.dupe(u8, item_type.string);
    } else null;

    // The registry hash map may move a property as extensions register settings.
    const default = try arena.create(std.json.Value);
    default.* = try configuration.cloneValue(arena, property.default);
    return .{
        .key = try arena.dupe(u8, key),
        .value = default,
        .description = description.items,
        .description_is_markdown = property.markdown_description != null,
        .keywords = property.keywords,
        .deprecation_message = property.markdown_deprecation_message orelse property.deprecation_message,
        .deprecation_message_is_markdown = property.markdown_deprecation_message != null,
        .deprecation_message_severity = property.deprecation_message_severity,
        .deprecation_message_show_in_settings = property.deprecation_message_show_in_settings,
        .scope = property.scope,
        .type_name = property.value_type,
        .value_types = property.value_types,
        .array_item_type = array_item_type,
        .enum_values = property.enum_values,
        .enum_descriptions = property.markdown_enum_descriptions orelse property.enum_descriptions,
        .enum_descriptions_are_markdown = property.markdown_enum_descriptions != null,
        .enum_item_labels = property.enum_item_labels,
        .unique_items = property.unique_items,
        .tags = property.tags,
        .restricted = property.restricted,
        .disallow_sync_ignore = property.disallow_sync_ignore,
        .extension_info = if (property.extension_id) |id| .{ .id = id, .display_name = property.extension_display_name } else null,
        .all_keys_are_boolean = all_keys_boolean,
        .edit_presentation = property.edit_presentation,
        .order = property.order,
        .is_language_tag_setting = is_language_tag,
        .default_value_source = toDefaultValueSource(property.default_value_source),
        .value_type = value_type,
        .validator = preferencesValidation.createValidator(.{
            .value_type = property.value_type,
            .value_types = property.value_types,
            .enum_values = property.enum_values,
            .any_of = property.any_of,
            .items = property.items,
            .minimum = property.minimum,
            .maximum = property.maximum,
            .unique_items = property.unique_items orelse false,
        }),
    };
}

fn hasType(types: ?[]const []const u8, wanted: []const u8) bool {
    const list = types orelse return false;
    for (list) |entry| {
        if (std.mem.eql(u8, entry, wanted)) return true;
    }
    return false;
}

fn allKeysAreBoolean(property: *const registry_mod.Property) bool {
    const object = property.object_properties orelse return false;
    if (object != .object or object.object.count() == 0) return false;
    var iterator = object.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) return false;
        const type_value = entry.value_ptr.object.get("type") orelse return false;
        if (type_value != .string or !std.mem.eql(u8, type_value.string, "boolean")) return false;
    }
    return true;
}

fn toDefaultValueSource(source: ?registry_mod.ConfigurationDefaultSource) ?preferences.DefaultValueSource {
    const value = source orelse return null;
    return switch (value) {
        .string => |text| .{ .string = text },
        .extension => |extension| .{ .extension = .{ .id = extension.id, .display_name = extension.display_name } },
    };
}

test "DefaultSettings: builds ordered groups with UI metadata" {
    const allocator = std.testing.allocator;
    const registry = try registry_mod.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfigurationNode(.{
        .id = "editor",
        .title = "Text Editor",
        .order = 1,
        .properties = &.{
            .{
                .key = "editor.fontSize",
                .value_type = "number",
                .default = .{ .integer = 14 },
                .description = "Controls the font size.",
            },
            .{
                .key = "editor.fontFamily",
                .value_type = "string",
                .default = .{ .string = "monospace" },
                .description = "Controls the font family.",
                .order = 2,
            },
        },
    });
    try registry.registerConfigurationNode(.{
        .id = "files",
        .title = "Files",
        .order = 2,
        .properties = &.{.{ .key = "files.autoSave", .value_type = "string", .enum_values = &.{ .{ .string = "off" }, .{ .string = "afterDelay" } }, .default = .{ .string = "off" } }},
    });

    const defaults = try DefaultSettings.init(allocator, registry);
    defer defaults.deinit();
    const groups = defaults.getRegisteredGroups();
    try std.testing.expectEqual(@as(usize, 2), groups.len);
    try std.testing.expectEqualStrings("Text Editor", groups[0].title);
    try std.testing.expectEqual(@as(usize, 2), groups[0].sections[0].settings.len);
    try std.testing.expectEqualStrings("editor.fontFamily", groups[0].sections[0].settings[0].key);
    try std.testing.expectEqualStrings("Controls the font family.", groups[0].sections[0].settings[0].description[0]);
    try std.testing.expectEqual(SettingValueType.enum_value, groups[1].sections[0].settings[0].value_type);
    try std.testing.expectEqual(@as(i64, 14), groups[0].sections[0].settings[1].value.?.integer);

    const model = try Settings2EditorModel.init(allocator, defaults, false);
    defer model.deinit();
    try std.testing.expect(model.getSetting("editor.fontSize") != null);

    const text = try defaults.toJsonText(allocator);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "// Controls the font size.") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"editor.fontSize\": 14") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"files.autoSave\": \"off\"") != null);
}

test "DefaultSettings: groups by title across section ids" {
    const allocator = std.testing.allocator;
    const registry = try registry_mod.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfigurationNode(.{ .id = "a", .title = "Shared", .properties = &.{.{ .key = "a.one", .value_type = "boolean", .default = .{ .bool = true } }} });
    try registry.registerConfigurationNode(.{ .id = "b", .title = "Shared", .properties = &.{.{ .key = "b.two", .value_type = "boolean", .default = .{ .bool = true } }} });
    const defaults = try DefaultSettings.init(allocator, registry);
    defer defaults.deinit();
    const groups = defaults.getRegisteredGroups();
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    try std.testing.expectEqualStrings("Shared", groups[0].title);
    try std.testing.expectEqual(@as(usize, 2), groups[0].sections[0].settings.len);
}

test "DefaultSettings: merges an untitled group into a later titled group with the same id" {
    const allocator = std.testing.allocator;
    const registry = try registry_mod.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfigurationNode(.{ .id = "x", .properties = &.{.{ .key = "x.one", .value_type = "boolean", .default = .{ .bool = true } }} });
    try registry.registerConfigurationNode(.{ .id = "x", .title = "Named", .properties = &.{.{ .key = "x.two", .value_type = "boolean", .default = .{ .bool = true } }} });
    const defaults = try DefaultSettings.init(allocator, registry);
    defer defaults.deinit();
    const groups = defaults.getRegisteredGroups();
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    try std.testing.expectEqualStrings("Named", groups[0].title);
    try std.testing.expectEqual(@as(usize, 2), groups[0].sections[0].settings.len);
}

test "DefaultSettings: separates same id with different titles and different extensions" {
    const allocator = std.testing.allocator;
    const registry = try registry_mod.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfigurationNode(.{ .id = "x", .title = "First", .properties = &.{.{ .key = "x.one", .value_type = "boolean", .default = .{ .bool = true } }} });
    try registry.registerConfigurationNode(.{ .id = "x", .title = "Second", .properties = &.{.{ .key = "x.two", .value_type = "boolean", .default = .{ .bool = true } }} });
    try registry.registerConfigurationNode(.{
        .id = "y",
        .title = "Ext",
        .extension_info = .{ .id = "publisher.one" },
        .properties = &.{.{ .key = "y.one", .value_type = "boolean", .default = .{ .bool = true } }},
    });
    try registry.registerConfigurationNode(.{
        .id = "y",
        .title = "Ext",
        .extension_info = .{ .id = "publisher.two" },
        .properties = &.{.{ .key = "y.two", .value_type = "boolean", .default = .{ .bool = true } }},
    });
    const defaults = try DefaultSettings.init(allocator, registry);
    defer defaults.deinit();
    const groups = defaults.getRegisteredGroups();
    try std.testing.expectEqual(@as(usize, 4), groups.len);
}

test "DefaultSettings: sorts groups by order and settings by key" {
    const allocator = std.testing.allocator;
    const registry = try registry_mod.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfigurationNode(.{ .id = "later", .title = "Later", .order = 20, .properties = &.{.{ .key = "later.b", .value_type = "boolean", .default = .{ .bool = true } }} });
    try registry.registerConfigurationNode(.{ .id = "first", .title = "First", .order = 10, .properties = &.{
        .{ .key = "first.z", .value_type = "boolean", .default = .{ .bool = true } },
        .{ .key = "first.a", .value_type = "boolean", .default = .{ .bool = true } },
    } });
    const defaults = try DefaultSettings.init(allocator, registry);
    defer defaults.deinit();
    const groups = defaults.getRegisteredGroups();
    try std.testing.expectEqual(@as(usize, 2), groups.len);
    try std.testing.expectEqualStrings("First", groups[0].title);
    try std.testing.expectEqualStrings("first.a", groups[0].sections[0].settings[0].key);
    try std.testing.expectEqualStrings("Later", groups[1].title);
}

test "DefaultSettings: preserves deprecation message presentation" {
    const allocator = std.testing.allocator;
    const registry = try registry_mod.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfigurationNode(.{
        .id = "deprecated",
        .title = "Deprecated",
        .properties = &.{.{
            .key = "deprecated.setting",
            .value_type = "boolean",
            .default = .{ .bool = true },
            .markdown_deprecation_message = "**Do not use.**",
            .deprecation_message = "Do not use.",
            .deprecation_message_severity = "warning",
            .deprecation_message_show_in_settings = true,
        }},
    });
    const defaults = try DefaultSettings.init(allocator, registry);
    defer defaults.deinit();
    const setting = defaults.getRegisteredGroups()[0].sections[0].settings[0];
    try std.testing.expectEqualStrings("**Do not use.**", setting.deprecation_message.?);
    try std.testing.expect(setting.deprecation_message_is_markdown);
    try std.testing.expectEqualStrings("warning", setting.deprecation_message_severity.?);
    try std.testing.expect(setting.deprecation_message_show_in_settings);
}

test "DefaultSettings: classifies exclude and include map settings" {
    const allocator = std.testing.allocator;
    const registry = try registry_mod.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registry.registerConfigurationNode(.{
        .id = "files",
        .title = "Files",
        .properties = &.{
            .{ .key = "files.exclude", .value_type = "object", .default = .{ .object = .{} } },
            .{ .key = "files.readonlyInclude", .value_type = "object", .default = .{ .object = .{} } },
        },
    });
    const defaults = try DefaultSettings.init(allocator, registry);
    defer defaults.deinit();
    const settings = defaults.getRegisteredGroups()[0].sections[0].settings;
    try std.testing.expectEqual(SettingValueType.exclude, settings[0].value_type);
    try std.testing.expectEqual(SettingValueType.include, settings[1].value_type);
}
