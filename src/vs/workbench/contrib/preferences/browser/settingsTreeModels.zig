// Port of the model half of
// `src/vs/workbench/contrib/preferences/browser/settingsTreeModels.ts` plus the
// TOC resolution helpers from `settingsTree.ts`.
//
// The browser file defines one subclass per element kind and stores DOM-free
// element objects that the tree renderer consumes. The terminal keeps a single
// `SettingsTreeElement` with a `kind` tag; the group/setting decision data,
// value inspection, scope/tag filters and TOC resolution are preserved. Text
// ranges do not exist in the terminal catalog, so they are omitted.
const std = @import("std");
const Allocator = std.mem.Allocator;
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const preferences = @import("../../../services/preferences/common/preferences.zig");
const wordifyKey = @import("../common/preferences.zig").wordifyKey;
const preferencesModels = @import("../../../services/preferences/common/preferencesModels.zig");
const settingsLayout = @import("./settingsLayout.zig");

pub const ISetting = preferences.ISetting;
pub const ISettingsGroup = preferences.ISettingsGroup;
pub const SettingValueType = preferences.SettingValueType;
pub const SettingsTarget = preferences.SettingsTarget;
pub const ConfigurationTarget = configuration.ConfigurationTarget;
pub const Value = preferences.Value;

pub const ISettingsEditorViewState = struct {
    settings_target: SettingsTarget = .user,
    query: ?[]const u8 = null,
    tag_filters: []const []const u8 = &.{},
    extension_filters: []const []const u8 = &.{},
    feature_filters: []const []const u8 = &.{},
    id_filters: []const []const u8 = &.{},
    language_filter: ?[]const u8 = null,
    category_filter: ?[]const u8 = null,
};

pub const Kind = enum { group, setting };

pub const SettingsTreeElement = struct {
    id: []const u8,
    label: []const u8,
    kind: Kind,
    level: usize = 0,
    parent: ?*SettingsTreeElement = null,
    children: []*SettingsTreeElement = &.{},
    is_first_group: bool = false,
    count: usize = 0,

    // Setting element state (null for group elements).
    setting: ?*const ISetting = null,
    value: ?*const Value = null,
    default_value: ?*const Value = null,
    is_configured: bool = false,
    overridden_scope_list: []const ConfigurationTarget = &.{},
    overridden_languages: []const []const u8 = &.{},
    computed_tags: []const []const u8 = &.{},
    description: []const []const u8 = &.{},
};

/// One resolved TOC node. `settings` are the settings assigned to this node
/// after its children consumed their own matches (upstream depth-first order).
pub const ResolvedTOC = struct {
    id: []const u8,
    label: []const u8,
    order: ?i64 = null,
    settings: []*const ISetting = &.{},
    children: []*ResolvedTOC = &.{},
};

pub const InspectResult = struct {
    inspected: configuration.InspectValue = .{},
    is_configured: bool = false,
    overridden_scope_list: []const ConfigurationTarget = &.{},
    overridden_languages: []const []const u8 = &.{},
};

/// Upstream `inspectSetting`. Selects the inspected `IInspectValue` for the
/// current settings target and language filter.
pub fn inspectSetting(
    allocator: Allocator,
    key: []const u8,
    target: SettingsTarget,
    language_filter: ?[]const u8,
    configuration_service: configuration.IConfigurationService,
) InspectResult {
    const overrides: configuration.Overrides = .{
        .override_identifier = language_filter,
        .resource = switch (target) {
            .folder => |folder| folder,
            else => null,
        },
    };
    const inspected = configuration_service.inspect(key, overrides);
    const scope = switch (target) {
        .user => inspected.user_inspect,
        .workspace => inspected.workspace_inspect,
        .folder => inspected.workspace_folder_inspect,
    };
    var overridden = std.array_list.Managed(ConfigurationTarget).init(allocator);
    const tag = std.meta.activeTag(target);
    if (inspected.user_inspect.value != null and tag != .user) overridden.append(.USER_LOCAL) catch {};
    if (inspected.workspace_inspect.value != null and tag != .workspace) overridden.append(.WORKSPACE) catch {};
    if (inspected.workspace_folder_inspect.value != null and tag != .folder) overridden.append(.WORKSPACE_FOLDER) catch {};

    var languages: std.ArrayList([]const u8) = .empty;
    for (inspected.user_inspect.overrides) |override| {
        for (override.identifiers) |identifier| languages.append(allocator, identifier) catch {};
    }
    for (inspected.workspace_inspect.overrides) |override| {
        for (override.identifiers) |identifier| languages.append(allocator, identifier) catch {};
    }
    return .{
        .inspected = scope,
        .is_configured = scope.value != null,
        .overridden_scope_list = overridden.toOwnedSlice() catch &.{},
        .overridden_languages = languages.toOwnedSlice(allocator) catch &.{},
    };
}

pub const SettingsTreeModel = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    configuration_service: configuration.IConfigurationService,
    view_state: ISettingsEditorViewState = .{},
    root: ?*SettingsTreeElement = null,
    elements_by_key: std.StringHashMap(*SettingsTreeElement),

    pub fn init(allocator: Allocator, configuration_service: configuration.IConfigurationService) !*SettingsTreeModel {
        const self = try allocator.create(SettingsTreeModel);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .configuration_service = configuration_service,
            .elements_by_key = std.StringHashMap(*SettingsTreeElement).init(allocator),
        };
        return self;
    }

    pub fn deinit(self: *SettingsTreeModel) void {
        self.elements_by_key.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    /// Rebuilds the element tree from the catalog groups and the current view
    /// state (target, category and language). Search results use
    /// `updateFromToc` with a search-specific resolved tree instead.
    pub fn updateFromGroups(self: *SettingsTreeModel, groups: []const ISettingsGroup) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const resolved = try resolveSettingsTree(scratch.allocator(), settingsLayout.tocData, groups, .{
            .category = self.view_state.category_filter,
        });
        try self.updateFromToc(resolved);
    }

    pub fn updateFromToc(self: *SettingsTreeModel, resolved: *ResolvedTOC) !void {
        _ = self.arena.reset(.free_all);
        self.elements_by_key.clearRetainingCapacity();
        const arena = self.arena.allocator();
        const root = try arena.create(SettingsTreeElement);
        root.* = .{ .id = try arena.dupe(u8, resolved.id), .label = try arena.dupe(u8, resolved.label), .kind = .group, .level = 0 };
        root.children = try self.buildChildren(arena, resolved, root, 1);
        root.count = root.children.len;
        if (root.children.len > 0) root.children[0].is_first_group = true;
        self.root = root;
    }

    fn buildChildren(
        self: *SettingsTreeModel,
        arena: Allocator,
        resolved: *const ResolvedTOC,
        parent: *SettingsTreeElement,
        level: usize,
    ) ![]*SettingsTreeElement {
        var children = std.array_list.Managed(*SettingsTreeElement).init(arena);
        for (resolved.settings) |setting| {
            const element = try self.createSettingElement(arena, setting, parent, level);
            if (element) |created| try children.append(created);
        }
        for (resolved.children) |child| {
            if (allChildrenEmpty(child)) continue;
            const group = try arena.create(SettingsTreeElement);
            group.* = .{
                .id = try arena.dupe(u8, child.id),
                .label = try arena.dupe(u8, child.label),
                .kind = .group,
                .level = level,
                .parent = parent,
            };
            group.children = try self.buildChildren(arena, child, group, level + 1);
            group.count = countSettings(child);
            try children.append(group);
        }
        return children.toOwnedSlice();
    }

    fn createSettingElement(
        self: *SettingsTreeModel,
        arena: Allocator,
        setting: *const ISetting,
        parent: *SettingsTreeElement,
        level: usize,
    ) !?*SettingsTreeElement {
        if (!matchesAllTags(setting, self.view_state.tag_filters, self.configuration_service, self.view_state.settings_target, self.view_state.language_filter)) return null;
        if (!matchesScope(setting, self.view_state.settings_target)) return null;
        if (!matchesAnyExtension(setting, self.view_state.extension_filters)) return null;
        if (!matchesAnyFeature(setting, self.view_state.feature_filters)) return null;
        if (!matchesAnyId(setting, self.view_state.id_filters)) return null;
        if (!matchesAllLanguages(setting, self.view_state.language_filter)) return null;

        const inspected = inspectSetting(arena, setting.key, self.view_state.settings_target, self.view_state.language_filter, self.configuration_service);
        const element = try arena.create(SettingsTreeElement);
        const stored_key = try arena.dupe(u8, setting.key);
        element.* = .{
            .id = stored_key,
            .label = try displayTitle(arena, setting, parent.id),
            .kind = .setting,
            .level = level,
            .parent = parent,
            .setting = setting,
            .value = inspected.inspected.value orelse setting.value,
            .default_value = self.defaultValue(setting.key),
            .is_configured = inspected.is_configured,
            .overridden_scope_list = inspected.overridden_scope_list,
            .overridden_languages = inspected.overridden_languages,
            .computed_tags = try computedTags(arena, setting, inspected.is_configured),
            .description = setting.description,
        };
        const entry = try self.elements_by_key.getOrPut(stored_key);
        if (!entry.found_existing) entry.value_ptr.* = element;
        return element;
    }

    fn defaultValue(self: *SettingsTreeModel, key: []const u8) ?*const Value {
        const inspected = self.configuration_service.inspect(key, .{});
        return inspected.default_inspect.value;
    }

    pub fn getElementsByName(self: *SettingsTreeModel, key: []const u8) ?*SettingsTreeElement {
        return self.elements_by_key.get(key);
    }

    pub fn reinspectSettings(self: *SettingsTreeModel) void {
        var iterator = self.elements_by_key.valueIterator();
        while (iterator.next()) |element_ptr| {
            const element = element_ptr.*;
            const setting = element.setting orelse continue;
            const inspected = inspectSetting(self.arena.allocator(), setting.key, self.view_state.settings_target, self.view_state.language_filter, self.configuration_service);
            element.is_configured = inspected.is_configured;
            element.value = inspected.inspected.value orelse setting.value;
            element.overridden_scope_list = inspected.overridden_scope_list;
        }
    }
};

pub fn settingKeyToDisplayFormat(allocator: std.mem.Allocator, key: []const u8, group_id: []const u8, language_tag: bool) !struct { category: []const u8, label: []const u8 } {
    const dot = std.mem.lastIndexOfScalar(u8, key, '.');
    const final_key = if (dot) |n| key[n + 1 ..] else key;
    var label: ?[]const u8 = null;
    if (language_tag) {
        const tags = std.mem.trim(u8, final_key, "[]");
        const plain = try std.mem.replaceOwned(u8, allocator, tags, "][", ", ");
        defer allocator.free(plain);
        return .{ .category = "", .label = try std.fmt.allocPrint(allocator, "[] {s}", .{plain}) };
    }
    const overrides = .{
        .{ "chat.agent.sandbox.network.allowNetwork", "Allow Outbound Connections" },
        .{ "chat.agent.sandbox.allowUnsandboxedCommands", "Allow Sandbox Bypass" },
        .{ "chat.agent.sandbox.mcpServers", "Sandbox MCP Servers" },
        .{ "chat.agent.sandbox.lspServers", "Sandbox LSP Servers" },
        .{ "chat.agent.sandbox.credentials.authenticategit", "Authenticate git" },
        .{ "chat.agent.sandbox.credentials.authenticategh", "Authenticate gh" },
        .{ "chat.agent.sandbox.credentials.envVars", "Masked environment variables" },
        .{ "chat.agent.sandbox.fileSystem.userConfiguredPaths", "User-Configured Paths" },
    };
    inline for (overrides) |item| {
        if (std.mem.eql(u8, key, item[0])) label = item[1];
    }
    const group = try allocator.dupe(u8, group_id);
    defer allocator.free(group);
    std.mem.replaceScalar(u8, group, '/', '.');
    var category = key[0 .. dot orelse 0];
    var parts: []const u8 = group;
    if (!std.ascii.endsWithIgnoreCase(category, "insiders") and std.ascii.endsWithIgnoreCase(parts, "insiders")) {
        parts = std.mem.trimEnd(u8, parts[0 .. parts.len - "insiders".len], "-");
    }
    const normalized = try allocator.dupe(u8, parts);
    defer allocator.free(normalized);
    var used: usize = 0;
    var it = std.mem.splitScalar(u8, parts, '.');
    while (it.next()) |part| {
        if (used != 0) {
            normalized[used] = '.';
            used += 1;
        }
        const start = used;
        for (part) |c| {
            if (c != '-') {
                normalized[used] = c;
                used += 1;
            }
        }
        if (!std.ascii.eqlIgnoreCase(normalized[start..used], category)) {
            @memcpy(normalized[start..][0..part.len], part);
            used = start + part.len;
        }
    }
    const group_parts = normalized[0..used];
    for ([_]bool{ true, false }) |forward| {
        var prefix = group_parts;
        while (prefix.len > 0) {
            if (std.ascii.startsWithIgnoreCase(category, prefix) and (category.len == prefix.len or category[prefix.len] == '.')) {
                category = category[@min(category.len, prefix.len + 1)..];
                break;
            }
            if (forward) {
                prefix = prefix[0 .. std.mem.lastIndexOfScalar(u8, prefix, '.') orelse break];
            } else {
                prefix = prefix[(std.mem.indexOfScalar(u8, prefix, '.') orelse break) + 1 ..];
            }
        }
        if (category.len != (dot orelse 0)) break;
    }
    const display_category = try wordifyKey(allocator, category);
    errdefer allocator.free(display_category);
    return .{ .category = display_category, .label = if (label) |override| try allocator.dupe(u8, override) else try wordifyKey(allocator, final_key) };
}

fn displayTitle(arena: Allocator, setting: *const ISetting, group_id: []const u8) ![]const u8 {
    const parts = try settingKeyToDisplayFormat(arena, setting.key, group_id, setting.is_language_tag_setting);
    if (parts.category.len == 0) return parts.label;
    return std.fmt.allocPrint(arena, "{s}: {s}", .{ parts.category, parts.label });
}

fn startsWithCategory(category: []const u8, id: []const u8) bool {
    return category.len > id.len and std.mem.startsWith(u8, category, id) and category[id.len] == '/';
}

fn countSettings(node: *const ResolvedTOC) usize {
    var count = node.settings.len;
    for (node.children) |child| count += countSettings(child);
    return count;
}

fn allChildrenEmpty(node: *const ResolvedTOC) bool {
    if (node.settings.len > 0) return false;
    for (node.children) |child| {
        if (!allChildrenEmpty(child)) return false;
    }
    return true;
}

pub const ResolveOptions = struct {
    /// Only resolve the TOC branch with this id (the selected category).
    category: ?[]const u8 = null,
    language_filter: ?[]const u8 = null,
};

/// Upstream `resolveSettingsTree`/`_resolveSettingsTree`. Children consume
/// their matching settings first; a parent then receives the remaining
/// settings (and its own patterns). Empty branches are dropped. The caller owns
/// the arena the result is allocated in.
pub fn resolveSettingsTree(
    arena: Allocator,
    toc: settingsLayout.TOCEntry([]const u8),
    groups: []const ISettingsGroup,
    options: ResolveOptions,
) !*ResolvedTOC {
    var all = std.array_list.Managed(*const ISetting).init(arena);
    for (groups) |group| {
        for (group.sections) |section| {
            for (section.settings, 0..) |_, index| {
                try all.append(&section.settings[index]);
            }
        }
    }
    var used = std.StringHashMap(void).init(arena);
    return (try resolveNode(arena, toc, all.items, &used, options)) orelse blk: {
        const empty = try arena.create(ResolvedTOC);
        empty.* = .{ .id = "root", .label = "root" };
        break :blk empty;
    };
}

fn resolveNode(
    arena: Allocator,
    toc: settingsLayout.TOCEntry([]const u8),
    all: []*const ISetting,
    used: *std.StringHashMap(void),
    options: ResolveOptions,
) !?*ResolvedTOC {
    if (toc.hide) return null;
    if (options.category) |category| {
        if (!std.mem.eql(u8, toc.id, "root") and
            !std.mem.eql(u8, toc.id, category) and
            !startsWithCategory(category, toc.id))
        {
            return null;
        }
    }
    var children = std.array_list.Managed(*ResolvedTOC).init(arena);
    for (toc.children) |child| {
        if (try resolveNode(arena, child, all, used, options)) |resolved| {
            try children.append(resolved);
        }
    }

    var settings = std.array_list.Managed(*const ISetting).init(arena);
    for (all) |setting| {
        if (used.contains(setting.key)) continue;
        var matches = false;
        for (toc.settings) |pattern| {
            if (pattern.len > 5 and std.mem.startsWith(u8, pattern, "@tag:")) {
                if (hasTag(setting, pattern[5..])) matches = true;
            } else if (settingMatches(pattern, setting.key)) {
                matches = true;
            }
        }
        if (!matches) continue;
        try used.put(setting.key, {});
        try settings.append(setting);
    }
    sortSettings(settings.items);

    if (children.items.len == 0 and settings.items.len == 0) return null;
    const result = try arena.create(ResolvedTOC);
    result.* = .{
        .id = try arena.dupe(u8, toc.id),
        .label = try arena.dupe(u8, toc.label),
        .order = toc.order,
        .settings = try settings.toOwnedSlice(),
        .children = try children.toOwnedSlice(),
    };
    return result;
}

fn settingMatches(pattern: []const u8, key: []const u8) bool {
    var p: usize = 0;
    var k: usize = 0;
    var star: ?usize = null;
    var match: usize = 0;
    while (k < key.len) {
        if (p < pattern.len and (std.ascii.toLower(pattern[p]) == std.ascii.toLower(key[k]) or pattern[p] == '?')) {
            p += 1;
            k += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            match = k;
            p += 1;
        } else if (star) |star_index| {
            p = star_index + 1;
            match += 1;
            k = match;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn sortSettings(settings: []*const ISetting) void {
    std.mem.sort(*const ISetting, settings, {}, struct {
        fn lessThan(_: void, a: *const ISetting, b: *const ISetting) bool {
            const a_status = settingStatus(a);
            const b_status = settingStatus(b);
            if (a_status != b_status) return a_status < b_status;
            const a_order = a.order orelse std.math.maxInt(i64);
            const b_order = b.order orelse std.math.maxInt(i64);
            if (a_order != b_order) return a_order < b_order;
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lessThan);
}

fn settingStatus(setting: *const ISetting) u8 {
    if (hasTag(setting, "experimental")) return 2;
    if (hasTag(setting, "preview")) return 1;
    return 0;
}

pub fn hasTag(setting: *const ISetting, tag: []const u8) bool {
    const tags = setting.tags orelse return false;
    for (tags) |candidate| {
        if (std.mem.eql(u8, candidate, tag)) return true;
    }
    return false;
}

pub fn matchesAllTags(
    setting: *const ISetting,
    tags: []const []const u8,
    configuration_service: configuration.IConfigurationService,
    target: SettingsTarget,
    language_filter: ?[]const u8,
) bool {
    if (tags.len == 0) return true;
    for (tags) |tag| {
        if (std.mem.eql(u8, tag, preferences.MODIFIED_SETTING_TAG)) {
            if (!isConfiguredForTarget(setting.key, target, language_filter, configuration_service)) return false;
        } else if (!hasTag(setting, tag)) {
            return false;
        }
    }
    return true;
}

fn isConfiguredForTarget(
    key: []const u8,
    target: SettingsTarget,
    language_filter: ?[]const u8,
    configuration_service: configuration.IConfigurationService,
) bool {
    const inspected = configuration_service.inspect(key, .{
        .override_identifier = language_filter,
        .resource = switch (target) {
            .folder => |folder| folder,
            else => null,
        },
    });
    return switch (target) {
        .user => inspected.user_inspect.value != null,
        .workspace => inspected.workspace_inspect.value != null,
        .folder => inspected.workspace_folder_inspect.value != null,
    };
}

pub fn matchesScope(setting: *const ISetting, target: SettingsTarget) bool {
    const scope = setting.scope orelse .WINDOW;
    return switch (target) {
        .user => true,
        .workspace, .folder => switch (scope) {
            .APPLICATION, .MACHINE, .APPLICATION_MACHINE => false,
            else => true,
        },
    };
}

pub fn matchesAnyExtension(setting: *const ISetting, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    const info = setting.extension_info orelse return false;
    for (filters) |filter| {
        if (std.mem.indexOf(u8, info.id, filter) != null) return true;
    }
    return false;
}

pub fn matchesAnyFeature(setting: *const ISetting, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |filter| {
        if (std.mem.startsWith(u8, setting.key, filter)) return true;
    }
    return false;
}

pub fn matchesAnyId(setting: *const ISetting, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |filter| {
        if (filter.len > 0 and filter[filter.len - 1] == '*') {
            if (std.mem.startsWith(u8, setting.key, filter[0 .. filter.len - 1])) return true;
        } else if (std.mem.eql(u8, setting.key, filter)) {
            return true;
        }
    }
    return false;
}

pub fn matchesAllLanguages(setting: *const ISetting, language_filter: ?[]const u8) bool {
    const language = language_filter orelse return true;
    if (!setting.is_language_tag_setting) return true;
    return std.mem.indexOf(u8, setting.key, language) != null;
}

fn computedTags(arena: Allocator, setting: *const ISetting, is_configured: bool) ![]const []const u8 {
    var tags: std.ArrayList([]const u8) = .empty;
    if (setting.tags) |existing| {
        for (existing) |tag| try tags.append(arena, tag);
    }
    if (is_configured) try tags.append(arena, preferences.MODIFIED_SETTING_TAG);
    return tags.toOwnedSlice(arena);
}

pub const ParsedQuery = struct {
    text: []const u8 = "",
    tag_filters: []const []const u8 = &.{},
    extension_filters: []const []const u8 = &.{},
    feature_filters: []const []const u8 = &.{},
    id_filters: []const []const u8 = &.{},
    language_filter: ?[]const u8 = null,
};

/// Upstream `parseQuery`. Tokens are split on whitespace; the `@tag:`, `@ext:`,
/// `@feature:`, `@id:` and `@lang:` tokens become filters, and `@modified` is a
/// tag filter.
pub fn parseQuery(allocator: Allocator, query: []const u8) !ParsedQuery {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var tags: std.ArrayList([]const u8) = .empty;
    errdefer tags.deinit(allocator);
    var extensions: std.ArrayList([]const u8) = .empty;
    errdefer extensions.deinit(allocator);
    var features: std.ArrayList([]const u8) = .empty;
    errdefer features.deinit(allocator);
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer ids.deinit(allocator);
    var language: ?[]const u8 = null;

    var tokens = std.mem.tokenizeAny(u8, query, " \t");
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "@modified")) {
            try tags.append(allocator, try allocator.dupe(u8, preferences.MODIFIED_SETTING_TAG));
        } else if (std.mem.startsWith(u8, token, "@tag:")) {
            try tags.append(allocator, try allocator.dupe(u8, token[5..]));
        } else if (std.mem.startsWith(u8, token, "@ext:")) {
            try extensions.append(allocator, try allocator.dupe(u8, token[5..]));
        } else if (std.mem.startsWith(u8, token, "@feature:")) {
            try features.append(allocator, try allocator.dupe(u8, token[9..]));
        } else if (std.mem.startsWith(u8, token, "@id:")) {
            try ids.append(allocator, try allocator.dupe(u8, token[4..]));
        } else if (std.mem.startsWith(u8, token, "@lang:")) {
            language = try allocator.dupe(u8, token[6..]);
        } else {
            if (text.items.len > 0) try text.append(allocator, ' ');
            try text.appendSlice(allocator, token);
        }
    }
    return .{
        .text = try text.toOwnedSlice(allocator),
        .tag_filters = try tags.toOwnedSlice(allocator),
        .extension_filters = try extensions.toOwnedSlice(allocator),
        .feature_filters = try features.toOwnedSlice(allocator),
        .id_filters = try ids.toOwnedSlice(allocator),
        .language_filter = language,
    };
}

pub fn freeParsedQuery(allocator: Allocator, query: *ParsedQuery) void {
    if (query.text.len > 0) allocator.free(query.text);
    if (query.tag_filters.len > 0) {
        for (query.tag_filters) |tag| allocator.free(tag);
        allocator.free(query.tag_filters);
    }
    if (query.extension_filters.len > 0) {
        for (query.extension_filters) |filter| allocator.free(filter);
        allocator.free(query.extension_filters);
    }
    if (query.feature_filters.len > 0) {
        for (query.feature_filters) |filter| allocator.free(filter);
        allocator.free(query.feature_filters);
    }
    if (query.id_filters.len > 0) {
        for (query.id_filters) |filter| allocator.free(filter);
        allocator.free(query.id_filters);
    }
    if (query.language_filter) |language| allocator.free(language);
}

test "settingsTreeModels: resolve children first and parent gets the rest" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const setting_a = ISetting{ .key = "editor.fontSize", .value_type = .number };
    const setting_b = ISetting{ .key = "editor.tabSize", .value_type = .number };
    const setting_c = ISetting{ .key = "files.eol", .value_type = .string };
    const groups = [_]ISettingsGroup{.{
        .id = "editor",
        .title = "Text Editor",
        .sections = &.{.{ .settings = &.{ setting_a, setting_b, setting_c } }},
    }};
    const resolved = try resolveSettingsTree(arena.allocator(), settingsLayout.tocData, &groups, .{});
    try std.testing.expect(resolved.children.len > 0);
    var found_editor = false;
    for (resolved.children) |child| {
        if (std.mem.eql(u8, child.id, "editor")) {
            found_editor = true;
            try std.testing.expect(child.children.len > 0);
        }
    }
    try std.testing.expect(found_editor);
}

test "settingsTreeModels: parses filters and free text" {
    const allocator = std.testing.allocator;
    var query = try parseQuery(allocator, "font @modified @tag:experimental @lang:typescript @id:editor.*");
    defer freeParsedQuery(allocator, &query);
    try std.testing.expectEqualStrings("font", query.text);
    try std.testing.expectEqual(@as(usize, 2), query.tag_filters.len);
    try std.testing.expectEqualStrings("modified", query.tag_filters[0]);
    try std.testing.expectEqualStrings("experimental", query.tag_filters[1]);
    try std.testing.expectEqualStrings("typescript", query.language_filter.?);
    try std.testing.expectEqual(@as(usize, 1), query.id_filters.len);
}

test "settingsTreeModels: wildcard setting patterns are case-insensitive" {
    try std.testing.expect(settingMatches("editor.*", "editor.fontSize"));
    try std.testing.expect(settingMatches("editor.font*", "editor.fontFamily"));
    try std.testing.expect(settingMatches("editor.*suggest*", "editor.quickSuggestions"));
    try std.testing.expect(!settingMatches("files.*", "editor.fontSize"));
    try std.testing.expect(settingMatches("EDITOR.FONT*", "editor.fontSize"));
}

test "Settings display format uses group paths, acronyms and known terms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][4][]const u8{
        .{ "foo.bar.etc", "foo/bar", "", "Etc" },
        .{ "foo.bar.etc", "something/foo", "Bar", "Etc" },
        .{ "fooBar.etcSomething", "foo", "Foo Bar", "Etc Something" },
        .{ "foo.1Leading.number", "", "Foo › 1 Leading", "Number" },
        .{ "powershell.somePowerShellSetting", "", "PowerShell", "Some PowerShell Setting" },
        .{ "css.someCssSetting", "", "CSS", "Some CSS Setting" },
        .{ "ocaml.server.extendedHover", "", "OCaml › Server", "Extended Hover" },
        .{ "chat.agent.sandbox.credentials.authenticategit", "chat.agent.sandbox.credentials", "", "Authenticate git" },
    }) |example| {
        const display = try settingKeyToDisplayFormat(arena.allocator(), example[0], example[1], false);
        try std.testing.expectEqualStrings(example[2], display.category);
        try std.testing.expectEqualStrings(example[3], display.label);
    }
}
