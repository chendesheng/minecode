// Port of the setting label formatting in
// `src/vs/workbench/contrib/preferences/common/preferences.ts`.
const std = @import("std");

pub const SETTINGS_EDITOR_COMMAND_CLEAR_SEARCH_RESULTS = "settings.action.clearSearchResults";
pub const SETTINGS_EDITOR_COMMAND_SUGGEST_FILTERS = "settings.action.suggestFilters";
pub const PREVIEW_INDICATOR_DESCRIPTION = "Preview setting: this setting controls a new feature that is still under refinement yet ready to use. Feedback is welcome.";
pub const EXPERIMENTAL_INDICATOR_DESCRIPTION = "Experimental setting: this setting controls a new feature that is actively being developed and may be unstable. It is subject to change or removal.";
pub const EXP_ASSIGNMENT_SETTING_TAG = "expassigned";

pub fn wordifyKey(allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    var words: std.ArrayList(u8) = .empty;
    defer words.deinit(allocator);
    for (key, 0..) |c, i| {
        if (c == '.' and i + 1 < key.len and (std.ascii.isLower(key[i + 1]) or std.ascii.isDigit(key[i + 1]))) {
            try words.appendSlice(allocator, " › ");
            continue;
        }
        if (std.ascii.isUpper(c) and i > 0 and (std.ascii.isLower(key[i - 1]) or std.ascii.isDigit(key[i - 1]) or
            (std.ascii.isUpper(key[i - 1]) and i + 1 < key.len and std.ascii.isLower(key[i + 1])))) try words.append(allocator, ' ');
        try words.append(allocator, if (i == 0 or key[i - 1] == '.') std.ascii.toUpper(c) else c);
    }
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var offset: usize = 0;
    while (offset < words.items.len) {
        const rest = words.items[offset..];
        var matched = false;
        if (offset == 0 or !isWord(words.items[offset - 1])) {
            for ([_][2][]const u8{
                .{ "power shell", "PowerShell" }, .{ "powershell", "PowerShell" }, .{ "javascript", "JavaScript" },
                .{ "typescript", "TypeScript" },  .{ "github", "GitHub" },         .{ "ocaml", "OCaml" },
                .{ "jet brains", "JetBrains" },   .{ "jetbrains", "JetBrains" },   .{ "re sharper", "ReSharper" },
                .{ "resharper", "ReSharper" },    .{ "css", "CSS" },               .{ "html", "HTML" },
                .{ "scss", "SCSS" },              .{ "less", "LESS" },             .{ "json", "JSON" },
                .{ "js", "JS" },                  .{ "ts", "TS" },                 .{ "ie", "IE" },
                .{ "id", "ID" },                  .{ "php", "PHP" },               .{ "scm", "SCM" },
            }) |mapping| {
                const n = mapping[0].len;
                if (std.ascii.startsWithIgnoreCase(rest, mapping[0]) and (rest.len == n or !isWord(rest[n]))) {
                    try result.appendSlice(allocator, mapping[1]);
                    offset += n;
                    matched = true;
                    break;
                }
            }
        }
        if (!matched) {
            try result.append(allocator, rest[0]);
            offset += 1;
        }
    }
    return result.toOwnedSlice(allocator);
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
