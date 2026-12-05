// Port of the model types in
// `src/vs/workbench/services/preferences/common/preferences.ts`.
//
// Terminal adaptation: the JSON-editor models keep text ranges because they
// edit a Monaco model; the terminal settings catalog has no document to map
// into, so the ranges are omitted from `ISetting`/`ISettingsGroup`. Everything
// that decides which settings exist, how they are described and how they are
// filtered is preserved.
const std = @import("std");
const instantiation = @import("../../../../platform/instantiation/common/instantiation.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const preferencesValidation = @import("./preferencesValidation.zig");

pub const Value = std.json.Value;
pub const ConfigurationScope = configuration.ConfigurationScope;
pub const ConfigurationTarget = configuration.ConfigurationTarget;

pub const preferences_service_id = instantiation.ServiceIdentifier(IPreferencesService, "preferencesService");

pub const SettingValueType = enum {
    null_value,
    enum_value,
    string,
    multiline_string,
    integer,
    number,
    boolean,
    array,
    exclude,
    include,
    complex,
    nullable_integer,
    nullable_number,
    object,
    boolean_object,
    language_tag,
    extension_toggle,
    complex_object,

    pub fn fromSchema(schema_type: []const u8, has_enum: bool, multiline: bool, nullable: bool) SettingValueType {
        if (has_enum) return .enum_value;
        if (std.mem.eql(u8, schema_type, "null")) return .null_value;
        if (std.mem.eql(u8, schema_type, "string")) return if (multiline) .multiline_string else .string;
        if (std.mem.eql(u8, schema_type, "integer")) return if (nullable) .nullable_integer else .integer;
        if (std.mem.eql(u8, schema_type, "number")) return if (nullable) .nullable_number else .number;
        if (std.mem.eql(u8, schema_type, "boolean")) return .boolean;
        if (std.mem.eql(u8, schema_type, "array")) return .array;
        if (std.mem.eql(u8, schema_type, "object")) return .object;
        return .complex;
    }
};

pub const ExtensionInfo = struct {
    id: []const u8,
    display_name: ?[]const u8 = null,
};

pub const DefaultValueSource = union(enum) {
    string: []const u8,
    extension: ExtensionInfo,
};

pub const Range = struct {
    offset: usize,
    length: usize,
};

pub const ISetting = struct {
    key: []const u8,
    /// The registry default value. Borrowed from the configuration registry;
    /// the catalog is rebuilt when the registry changes.
    value: ?*const Value = null,
    description: []const []const u8 = &.{},
    description_is_markdown: bool = false,
    keywords: ?[]const []const u8 = null,
    deprecation_message: ?[]const u8 = null,
    deprecation_message_is_markdown: bool = false,
    deprecation_message_severity: ?[]const u8 = null,
    deprecation_message_show_in_settings: bool = false,
    scope: ?ConfigurationScope = null,
    type_name: []const u8 = "object",
    value_types: ?[]const []const u8 = null,
    array_item_type: ?[]const u8 = null,
    enum_values: ?[]const []const u8 = null,
    enum_descriptions: ?[]const []const u8 = null,
    enum_descriptions_are_markdown: bool = false,
    enum_item_labels: ?[]const []const u8 = null,
    unique_items: ?bool = null,
    tags: ?[]const []const u8 = null,
    restricted: bool = false,
    disallow_sync_ignore: bool = false,
    extension_info: ?ExtensionInfo = null,
    all_keys_are_boolean: bool = false,
    edit_presentation: ?[]const u8 = null,
    order: ?i64 = null,
    is_language_tag_setting: bool = false,
    default_value_source: ?DefaultValueSource = null,
    /// Computed by the settings tree model for the current target and filter.
    value_type: SettingValueType = .complex,
    /// Upstream `ISetting.validator`; validates values before a write.
    validator: ?preferencesValidation.Validator = null,
};

pub const ISettingsSection = struct {
    title: ?[]const u8 = null,
    settings: []const ISetting = &.{},
};

pub const ISettingsGroup = struct {
    id: []const u8,
    title: []const u8,
    order: ?i64 = null,
    extension_info: ?ExtensionInfo = null,
    sections: []const ISettingsSection = &.{},
};

/// Upstream `SettingMatchType` bit flags. The terminal keeps the same values so
/// ranking and tests can be compared with the upstream source.
pub const SettingMatchType = struct {
    pub const none: u16 = 0;
    pub const language_tag_setting_match: u16 = 1 << 0;
    pub const remote_match: u16 = 1 << 1;
    pub const non_contiguous_query_in_setting_id: u16 = 1 << 2;
    pub const description_or_value_match: u16 = 1 << 3;
    pub const non_contiguous_words_in_settings_label: u16 = 1 << 4;
    pub const contiguous_words_in_settings_label: u16 = 1 << 5;
    pub const contiguous_query_in_setting_id: u16 = 1 << 6;
    pub const all_words_in_settings_label: u16 = 1 << 7;
    pub const exact_match: u16 = 1 << 8;
    pub const key_match_types: u16 = all_words_in_settings_label |
        contiguous_words_in_settings_label |
        non_contiguous_words_in_settings_label |
        non_contiguous_query_in_setting_id |
        contiguous_query_in_setting_id;

    pub fn has(bits: u16, flag: u16) bool {
        return bits & flag != 0;
    }
};

pub const ISettingMatch = struct {
    setting: *const ISetting,
    matches: ?[]const Range = null,
    match_type: u16 = SettingMatchType.none,
    key_match_score: i64 = 0,
    score: i64 = 0,
};

pub const RevealSetting = struct {
    key: []const u8,
    edit: bool = false,
};

pub const ISettingsEditorOptions = struct {
    target: ?ConfigurationTarget = null,
    folder_uri: ?[]const u8 = null,
    query: ?[]const u8 = null,
    reveal_setting: ?RevealSetting = null,
    focus_search: bool = false,
    json_editor: bool = false,
    open_to_side: bool = false,
};

pub const SearchResultIdx = enum(u8) {
    local,
    remote,
    new_extensions,
    embeddings,
    ai_selected,
};

pub const SettingMatchTypeNames = SettingMatchType;

pub const MODIFIED_SETTING_TAG = "modified";
pub const EXTENSION_SETTING_TAG = "ext:";
pub const FEATURE_SETTING_TAG = "feature:";
pub const ID_SETTING_TAG = "id:";
pub const LANGUAGE_SETTING_TAG = "lang:";
pub const GENERAL_TAG_SETTING_TAG = "tag:";
pub const POLICY_SETTING_TAG = "hasPolicy";
pub const ADVANCED_SETTING_TAG = "advanced";
pub const WORKSPACE_TRUST_SETTING_TAG = "workspaceTrust";
pub const REQUIRE_TRUSTED_WORKSPACE_SETTING_TAG = "requireTrustedWorkspace";
pub const ENABLE_LANGUAGE_FILTER = true;

pub const CONTEXT_SETTINGS_EDITOR = "inSettingsEditor";
pub const CONTEXT_SETTINGS_JSON_EDITOR = "inSettingsJSONEditor";
pub const CONTEXT_SETTINGS_SEARCH_FOCUS = "inSettingsSearch";
pub const CONTEXT_TOC_ROW_FOCUS = "settingsTocRowFocus";
pub const CONTEXT_SETTINGS_ROW_FOCUS = "settingRowFocus";
pub const CONTEXT_SETTINGS_FIRST_ROW_FOCUS = "settingFirstRowFocus";
pub const CONTEXT_PREFERENCES_SEARCH_FOCUS = "inPreferencesSearch";

pub const SettingsTarget = union(enum) {
    user,
    workspace,
    folder: []const u8,

    pub fn configurationTarget(self: SettingsTarget) ConfigurationTarget {
        return switch (self) {
            .user => .USER_LOCAL,
            .workspace => .WORKSPACE,
            .folder => .WORKSPACE_FOLDER,
        };
    }
};

pub const IPreferencesService = struct {
    context: *anyopaque,
    open_user_settings_fn: *const fn (*anyopaque) anyerror!void,
    open_global_keybinding_settings_fn: *const fn (*anyopaque, bool) anyerror!void,
    open_settings_fn: ?*const fn (*anyopaque, ISettingsEditorOptions) anyerror!void = null,
    open_settings_json_fn: ?*const fn (*anyopaque) anyerror!void = null,
    open_default_settings_fn: ?*const fn (*anyopaque) anyerror!void = null,

    pub fn openUserSettings(self: IPreferencesService) !void {
        try self.open_user_settings_fn(self.context);
    }

    pub fn openGlobalKeybindingSettings(self: IPreferencesService, textual: bool) !void {
        try self.open_global_keybinding_settings_fn(self.context, textual);
    }

    pub fn openSettings(self: IPreferencesService, options: ISettingsEditorOptions) !void {
        const open = self.open_settings_fn orelse return error.SettingsEditorUnavailable;
        try open(self.context, options);
    }

    pub fn openSettingsJson(self: IPreferencesService) !void {
        const open = self.open_settings_json_fn orelse return error.SettingsEditorUnavailable;
        try open(self.context);
    }

    pub fn openDefaultSettings(self: IPreferencesService) !void {
        const open = self.open_default_settings_fn orelse return error.SettingsEditorUnavailable;
        try open(self.context);
    }
};

/// Upstream `settingKeyToDisplayFormat`: the label shown for a setting key.
/// `group_id` is the settings group id (for example `editor`); the terminal
/// uses the same last-path-segment/prefix splitting.
pub fn settingKeyToDisplayFormat(allocator: std.mem.Allocator, key: []const u8, group_id: []const u8) !struct { category: []const u8, label: []const u8 } {
    const without_group = if (group_id.len > 0 and std.mem.startsWith(u8, key, group_id) and key.len > group_id.len + 1)
        key[group_id.len + 1 ..]
    else
        key;
    const cut = std.mem.lastIndexOfScalar(u8, without_group, '.') orelse 0;
    if (cut == 0) {
        const label = try camelCaseToWords(allocator, without_group);
        return .{ .category = "", .label = label };
    }
    const category = try camelCaseToWords(allocator, without_group[0..cut]);
    const label = try camelCaseToWords(allocator, without_group[cut + 1 ..]);
    return .{ .category = category, .label = label };
}

fn camelCaseToWords(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    for (text, 0..) |char, index| {
        if (index > 0 and std.ascii.isUpper(char) and !std.ascii.isUpper(text[index - 1])) {
            try result.append(allocator, ' ');
            try result.append(allocator, std.ascii.toLower(char));
        } else if (char == '_' or char == '-') {
            try result.append(allocator, ' ');
        } else {
            try result.append(allocator, char);
        }
    }
    return result.toOwnedSlice(allocator);
}

test "preferences: settingKeyToDisplayFormat splits the last path segment" {
    const allocator = std.testing.allocator;
    const editor = try settingKeyToDisplayFormat(allocator, "editor.fontSize", "editor");
    defer allocator.free(editor.category);
    defer allocator.free(editor.label);
    try std.testing.expectEqualStrings("font size", editor.label);
    try std.testing.expectEqualStrings("", editor.category);

    const scm = try settingKeyToDisplayFormat(allocator, "scm.diffDecorationsGutterWidth", "scm");
    defer allocator.free(scm.category);
    defer allocator.free(scm.label);
    try std.testing.expectEqualStrings("diff decorations gutter width", scm.label);
}

test "preferences: schema value type mapping" {
    try std.testing.expectEqual(SettingValueType.enum_value, SettingValueType.fromSchema("string", true, false, false));
    try std.testing.expectEqual(SettingValueType.multiline_string, SettingValueType.fromSchema("string", false, true, false));
    try std.testing.expectEqual(SettingValueType.nullable_integer, SettingValueType.fromSchema("integer", false, false, true));
    try std.testing.expectEqual(SettingValueType.boolean, SettingValueType.fromSchema("boolean", false, false, false));
    try std.testing.expectEqual(SettingValueType.array, SettingValueType.fromSchema("array", false, false, false));
}
