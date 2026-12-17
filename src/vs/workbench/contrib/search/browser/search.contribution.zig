// Port of the search action registrations in `src/vs/workbench/contrib/search/browser/search.contribution.ts`.
// The terminal registers these groups in its existing command-palette order.
const base = @import("searchActionsBase.zig");
const nav = @import("searchActionsNav.zig");
const replace = @import("searchActionsRemoveReplace.zig");
const toolbar = @import("searchActionsTopBar.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");

pub const search_actions = [_]@import("../../../../platform/actions/common/actions.zig").Action2{
    @import("searchActionsSymbol.zig").show_all_symbols,
    base.find_in_files,
    base.replace_in_files,
    nav.toggle_case_sensitive,
    nav.toggle_whole_word,
    nav.toggle_regex,
    nav.toggle_preserve_case,
    nav.focus_next_search_result,
    nav.focus_previous_search_result,
    replace.remove,
    replace.replace,
    replace.replace_all_in_file,
    replace.replace_all_in_folder,
    toolbar.clear_search_results,
};

pub const result_actions = [_]@import("../../../../platform/actions/common/actions.zig").Action2{
    toolbar.open_in_editor,
    toolbar.refresh_search_results,
    toolbar.view_as_tree,
    toolbar.view_as_list,
    toolbar.collapse_search_results,
    toolbar.expand_search_results,
    nav.toggle_query_details,
    @import("searchWidget.zig").toggle_replace_action,
    @import("searchWidget.zig").replace_all_action,
};

// "search" is the native activity alias for the upstream VIEWLET_ID.
pub fn registerViewContainer(registry: *@import("../../../common/views.zig").ViewContainersRegistry, keys: @import("../../../../platform/contextkey/common/contextkey.zig").IContextKeyService) !void {
    _ = try registry.register(.{
        .id = "search",
        .visibility_key = try keys.createKey(@import("../common/constants.zig").SearchContext.search_view_visible, .{ .boolean = false }),
        .title = "Search",
        .icon = terminal_icon.codicon(codicons.Codicon.search, "F"),
        .order = 1,
        .hide_if_empty = true,
    }, .sidebar, .{ .do_not_register_open_command = true });
}

pub fn registerViews(registry: *@import("../../../common/views.zig").ViewsRegistry) !void {
    try registry.registerViews(&.{.{
        .id = @import("../../../services/search/common/search.zig").VIEW_ID,
        .name = "Search",
        .can_toggle_visibility = false,
        .can_move = true,
    }}, "search");
}

/// Settings schema for the search settings the terminal search service reads.
pub const properties = [_]@import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{
        .key = "search.exclude",
        .value_type = "object",
        .description = "Configure glob patterns for excluding files and folders in fulltext searches and quick open. Inherits all glob patterns from the `#files.exclude#` setting.",
        .scope = .RESOURCE,
    },
    .{ .key = "search.useIgnoreFiles", .value_type = "boolean", .description = "Controls whether to use .gitignore and .ignore files when searching.", .default = .{ .bool = true }, .scope = .RESOURCE },
    .{ .key = "search.useParentIgnoreFiles", .value_type = "boolean", .description = "Controls whether to use .gitignore and .ignore files in parent folders when searching.", .default = .{ .bool = false }, .scope = .RESOURCE },
    .{ .key = "search.useGlobalIgnoreFiles", .value_type = "boolean", .description = "Controls whether to use global .gitignore and .ignore files when searching.", .default = .{ .bool = false }, .scope = .RESOURCE },
    .{ .key = "search.followSymlinks", .value_type = "boolean", .description = "Controls whether to follow symlinks while searching.", .default = .{ .bool = true }, .scope = .RESOURCE },
    .{ .key = "search.maxResults", .value_type = "number", .description = "Controls the maximum number of search results.", .default = .{ .integer = 20000 }, .scope = .RESOURCE },
};
