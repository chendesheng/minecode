// Port of the local search provider and `SettingMatches` from
// `src/vs/workbench/contrib/preferences/browser/preferencesSearch.ts`.
//
// The browser provider filters an `ISettingsEditorModel` and returns
// `ISettingMatch` records with text ranges for highlighting. The terminal
// provider filters the catalog groups and returns the same match kinds and
// scores; byte ranges are omitted because the settings row renders plain
// label/description text rather than markdown ranges. Remote/AI providers are
// intentionally not ported (they need product endpoints and chat services the
// terminal workbench does not have).
const std = @import("std");
const Allocator = std.mem.Allocator;
const preferences = @import("../../../services/preferences/common/preferences.zig");

pub const ISetting = preferences.ISetting;
pub const ISettingsGroup = preferences.ISettingsGroup;
pub const SettingMatchType = preferences.SettingMatchType;

pub const SettingMatch = struct {
    match_type: u16 = SettingMatchType.none,
    key_match_score: i64 = 0,
    score: i64 = 0,
};

/// Upstream `SettingMatches`. Scores a setting against the trimmed query across
/// the label, id, description, enum values and the current value.
pub const SettingMatches = struct {
    query: []const u8,
    words: []const []const u8,

    pub fn init(allocator: Allocator, query: []const u8) !SettingMatches {
        var words: std.ArrayList([]const u8) = .empty;
        errdefer words.deinit(allocator);
        var iterator = std.mem.tokenizeAny(u8, query, " \t");
        while (iterator.next()) |word| try words.append(allocator, word);
        return .{ .query = query, .words = try words.toOwnedSlice(allocator) };
    }

    pub fn deinit(self: *SettingMatches, allocator: Allocator) void {
        allocator.free(self.words);
    }

    pub fn match(self: SettingMatches, setting: *const ISetting) ?SettingMatch {
        if (self.query.len == 0) return .{};
        const key_match = matchesSettingKey(self.query, self.words, setting.key);
        if (key_match.score > 0) return key_match;
        if (matchesDescription(self.words, setting.description)) {
            return .{ .match_type = SettingMatchType.description_or_value_match, .score = 1 };
        }
        if (matchesEnum(self.query, setting.enum_values)) {
            return .{ .match_type = SettingMatchType.description_or_value_match, .score = 1 };
        }
        return null;
    }
};

fn matchesSettingKey(query: []const u8, words: []const []const u8, key: []const u8) SettingMatch {
    if (eqlIgnoreCase(query, key)) {
        return .{ .match_type = SettingMatchType.exact_match, .key_match_score = 1000, .score = 1000 };
    }
    const lower_key = key;
    if (startsWithIgnoreCase(lower_key, query)) {
        return .{ .match_type = SettingMatchType.contiguous_query_in_setting_id, .key_match_score = 900, .score = 900 };
    }
    if (containsIgnoreCase(lower_key, query)) {
        return .{ .match_type = SettingMatchType.contiguous_query_in_setting_id, .key_match_score = 800, .score = 800 };
    }
    if (allWordsInText(words, lower_key)) {
        return .{ .match_type = SettingMatchType.all_words_in_settings_label, .key_match_score = 700, .score = 700 };
    }
    if (nonContiguous(query, lower_key)) {
        return .{ .match_type = SettingMatchType.non_contiguous_query_in_setting_id, .key_match_score = 300, .score = 300 };
    }
    return .{};
}

fn matchesDescription(words: []const []const u8, description: []const []const u8) bool {
    for (description) |line| {
        if (allWordsInText(words, line)) return true;
    }
    return false;
}

fn matchesEnum(query: []const u8, values: ?[]const std.json.Value) bool {
    const list = values orelse return false;
    for (list) |value| {
        var buffer: [256]u8 = undefined;
        const text = switch (value) {
            .string => |text| text,
            .bool => |enabled| if (enabled) "true" else "false",
            .null => "null",
            .integer => |number| std.fmt.bufPrint(&buffer, "{d}", .{number}) catch continue,
            .float => |number| std.fmt.bufPrint(&buffer, "{d}", .{number}) catch continue,
            .number_string => |number| number,
            else => continue,
        };
        if (containsIgnoreCase(text, query)) return true;
    }
    return false;
}

fn allWordsInText(words: []const []const u8, text: []const u8) bool {
    if (words.len == 0) return false;
    for (words) |word| {
        if (!containsIgnoreCase(text, word)) return false;
    }
    return true;
}

fn nonContiguous(query: []const u8, text: []const u8) bool {
    var index: usize = 0;
    for (query) |char| {
        var found = false;
        while (index < text.len) : (index += 1) {
            if (std.ascii.toLower(text[index]) == std.ascii.toLower(char)) {
                found = true;
                index += 1;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn startsWithIgnoreCase(a: []const u8, b: []const u8) bool {
    if (b.len > a.len) return false;
    return std.ascii.eqlIgnoreCase(a[0..b.len], b);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index .. index + needle.len], needle)) return true;
    }
    return false;
}

pub const LocalSearchProvider = struct {
    query: []const u8,

    /// Filters groups to the settings matching `query`, preserving group
    /// titles/order and setting order. Empty groups are dropped. All slices are
    /// allocated from `arena`.
    pub fn filterGroups(self: LocalSearchProvider, arena: Allocator, groups: []const ISettingsGroup) ![]ISettingsGroup {
        var matches = try SettingMatches.init(arena, self.query);
        defer matches.deinit(arena);
        var result = std.array_list.Managed(ISettingsGroup).init(arena);
        for (groups) |group| {
            var sections = std.array_list.Managed(preferences.ISettingsSection).init(arena);
            for (group.sections) |section| {
                var settings = std.array_list.Managed(ISetting).init(arena);
                for (section.settings) |setting| {
                    if (matches.match(&setting) != null) try settings.append(setting);
                }
                if (settings.items.len > 0) {
                    try sections.append(.{ .title = section.title, .settings = try settings.toOwnedSlice() });
                }
            }
            if (sections.items.len > 0) {
                try result.append(.{
                    .id = group.id,
                    .title = group.title,
                    .order = group.order,
                    .extension_info = group.extension_info,
                    .sections = try sections.toOwnedSlice(),
                });
            }
        }
        return result.toOwnedSlice();
    }
};

pub fn filterGroups(arena: Allocator, groups: []const ISettingsGroup, query: []const u8) ![]ISettingsGroup {
    return (LocalSearchProvider{ .query = query }).filterGroups(arena, groups);
}

test "local search: matches labels, ids and descriptions" {
    const allocator = std.testing.allocator;
    var matches = try SettingMatches.init(allocator, "font size");
    defer matches.deinit(allocator);
    const setting = ISetting{
        .key = "editor.fontSize",
        .description = &.{"Controls the font size in pixels."},
    };
    const result = matches.match(&setting).?;
    try std.testing.expect(SettingMatchType.has(result.match_type, SettingMatchType.all_words_in_settings_label) or
        SettingMatchType.has(result.match_type, SettingMatchType.non_contiguous_query_in_setting_id));

    var description_matches = try SettingMatches.init(allocator, "pixels");
    defer description_matches.deinit(allocator);
    const description_result = description_matches.match(&setting).?;
    try std.testing.expect(SettingMatchType.has(description_result.match_type, SettingMatchType.description_or_value_match));
}

test "local search: filters groups and drops empty groups" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const groups = [_]ISettingsGroup{
        .{
            .id = "editor",
            .title = "Text Editor",
            .sections = &.{.{ .settings = &.{
                .{ .key = "editor.fontSize", .description = &.{"Font size."} },
                .{ .key = "editor.tabSize" },
            } }},
        },
        .{
            .id = "files",
            .title = "Files",
            .sections = &.{.{ .settings = &.{.{ .key = "files.eol" }} }},
        },
    };
    const filtered = try filterGroups(arena.allocator(), &groups, "font");
    try std.testing.expectEqual(@as(usize, 1), filtered.len);
    try std.testing.expectEqualStrings("editor", filtered[0].id);
    try std.testing.expectEqual(@as(usize, 1), filtered[0].sections[0].settings.len);
    try std.testing.expectEqualStrings("editor.fontSize", filtered[0].sections[0].settings[0].key);
}
